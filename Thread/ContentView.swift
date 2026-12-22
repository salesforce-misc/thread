/*
 * Copyright (c) 2026, Salesforce, Inc.
 * SPDX-License-Identifier: Apache-2.0
 *
 * Licensed under the Apache License, Version 2.0 (the "License");
 * you may not use this file except in compliance with the License.
 * You may obtain a copy of the License at
 *
 *     http://www.apache.org/licenses/LICENSE-2.0
 *
 * Unless required by applicable law or agreed to in writing, software
 * distributed under the License is distributed on an "AS IS" BASIS,
 * WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
 * See the License for the specific language governing permissions and
 * limitations under the License.
 */

import SwiftUI
import AppKit
import ApplicationServices
import UniformTypeIdentifiers

private enum PendingRecordingStart {
    case newSession
    case append(URL)
}

struct ContentView: View {
    // Process-lifetime services, owned by `ThreadApp` and injected here, so a
    // recording keeps running when the window closes and rebinds intact when it
    // reopens (rather than being replaced by a fresh, idle instance).
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var capture: AudioCaptureController
    @EnvironmentObject private var engine: AskEngine
    @EnvironmentObject private var meetings: MeetingDetector
    @EnvironmentObject private var notesSync: NotesSyncController
    @Environment(\.colorScheme) private var scheme
    @StateObject private var search = SearchController()
    @EnvironmentObject private var glossary: Glossary
    @StateObject private var enhanceTemplates = EnhanceTemplateStore()
    /// Shared state for the notch overlay; observed here so its record button can
    /// drive the same consent-aware start/stop as the toolbar's.
    @ObservedObject private var notchModel = NotchController.shared.model
    @ObservedObject private var calendar = AppleCalendarController.shared
    /// The open row. Held as a class so clicking from note to note updates the
    /// page and the list highlight without rebuilding the rest of the window.
    @State private var nav = NoteNavigation()
    /// Extra spoken languages for the open note. A new note starts from the last choice.
    @State private var extraLanguageIDs: [String] = NoteLanguages.lastUsed()
    @State private var languageChoices: [NoteLanguages.Choice] = []
    /// Home / note / live, without the file URL. The window only rebuilds when
    /// this changes, so moving between notes does not.
    @State private var selectionKind: NoteNavigation.Kind = .home
    private var selection: SidebarItem? { nav.item }
    @State private var columnVisibility: NavigationSplitViewVisibility =
        UserDefaults.standard.bool(forKey: "thread.hasSeenOnboarding") ? .all : .detailOnly
    @State private var pane: SessionPane = .transcript
    /// AI (sparkles) prompt panel floating over the detail area.
    @State private var showAI = false
    @State private var pendingRecordingStart: PendingRecordingStart?
    /// Incremented to ask the visible saved session to enhance its notes.
    @State private var enhanceTick = 0
    /// Incremented by ⌘L to open and focus the note's ask bar.
    @State private var askFocusTick = 0
    /// The ask field that lives on Home. Sending it opens the conversation panel.
    @State private var homeAsk = ""
    @State private var homeAskFocus = 0
    /// True while the Home field is clicked, so the suggestion pills are up
    /// before a message is sent.
    @State private var homeAskFocused = false
    /// Last five meetings, ordered by when the meeting happened.
    @State private var homeMeetings: [HomeMeeting] = []
    /// A model summary of those five lines. Loaded after the list, on its own.
    @State private var homeOverview = ""
    /// The calendar row whose description is open. Nil keeps every row closed.
    @State private var expandedCalendarEventID: String?
    /// Home has been scrolled off the greeting, so the top edge can fade.
    @State private var homeScrolledFromTop = false
    @State private var hoveringCalendarConnect = false
    /// A question typed on Home, handed to the conversation panel to send.
    @State private var askSeed = ""
    /// True while an AI note enhancement is running (drives the toolbar spinner).
    @State private var isEnhancing = false
    /// Glossary corrections detected by the last enhance, awaiting the user's
    /// confirmation. Non-empty → the right-side Glossary panel is shown.
    @State private var pendingCandidates: [GlossaryCandidate] = []
    /// True when the user opened the glossary to review *all* saved terms (as
    /// opposed to the post-enhance suggestion inbox).
    @State private var showAllTerms = false
    /// True when the Enhance template builder is docked on the right. Shares that
    /// side with Ask and the glossary.
    @State private var showTemplates = false
    /// True when the open note's tasks are docked on the right. Off at launch: the
    /// chip in the note header carries the count, and opening it is a choice.
    @State private var showNoteTasks = false
    /// True right after tapping New: show the expanded blank compose view (with
    /// Start in the top-right toolbar) instead of the compact idle window.
    /// Reset once a saved note is opened, so plain app-launch idle stays compact.
    @State private var composingNew = false
    /// The note just created by typing into a blank compose view — used to
    /// autofocus its editor after it promotes into a saved note.
    @State private var justPromotedURL: URL?
    /// The note opened at the end of first-run setup. The prompt stays on it
    /// until Done, including if they leave and come back.
    @State private var practiceNoteURL: URL?
    /// A note created by New Note before any typing. Left empty, it is removed.
    @State private var blankNoteURL: URL?
    /// True when the Setup surface is open. It replaces the detail area with an
    /// (empty for now) background; the folder sidebar stays put.
    @State private var showSetup = false
    /// Selection to restore when Back closes Setup. Setup temporarily clears the
    /// sidebar selection so clicking even the previously-open note selects it
    /// again and exits Setup.
    @State private var setupReturnSelection: SidebarItem?
    /// True when the central Tasks surface is open. Like Setup, it replaces the
    /// detail area with a glass panel while the folder sidebar stays put.
    @State private var showTasks = false
    /// Selection to restore when Back closes Tasks (mirrors `setupReturnSelection`).
    @State private var tasksReturnSelection: SidebarItem?
    /// Central Tasks filter, driven by the toolbar's All | Open switcher.
    @AppStorage("thread.allTasks.filter") private var taskFilter: TaskFilter = .all
    /// The one custom Enhance template expanded for editing in the template panel.
    @State private var editingEnhanceTemplateID: UUID?
    /// Appearance: "true" Liquid Glass (clear) vs the default tinted look.
    /// Observed here so toggling it re-renders every glass surface below.
    @AppStorage(AppAppearance.liquidGlassKey) private var liquidGlass = true
    @AppStorage(AppAppearance.colorSchemeKey) private var appColorScheme = AppColorScheme.system
    /// Whether the notch may appear. On by default. Off means it never shows.
    @AppStorage(AppSettings.notchEnabledKey) private var notchEnabled = false
    /// Mirror sessions into Apple Notes for reading on your phone. Off by default;
    /// a Thread folder is created only after they pick an account and press Create Folder.
    @AppStorage(AppSettings.notesSyncEnabledKey) private var notesSyncEnabled = false
    @AppStorage(AppSettings.notesSyncAccountKey) private var notesSyncAccount = NotesAccount.iCloud.rawValue
    /// Comma-separated identity aliases used by local AI to attribute tasks and
    /// references to the note-taker.
    @AppStorage(AppSettings.yourNamesKey) private var yourNames = ""
    /// Filename template used only when creating future unnamed sessions.
    @AppStorage(AppSettings.sessionNamingTemplateKey)
    private var sessionNamingTemplate = AppSettings.defaultSessionNamingTemplate
    /// UUID of the Enhance template notes use when they have not chosen their own.
    /// Empty resolves to Overview.
    @AppStorage(AppSettings.selectedEnhanceTemplateKey)
    private var selectedEnhanceTemplateID = ""

    /// Compact = idle on the blank live view with nothing to show. Recording,
    /// a transcript still on screen, or a saved note expands the window.
    /// Requiring `entries.isEmpty` avoids shrinking the window (and reflowing a
    /// full transcript into a tiny pane) during the async stop/teardown.
    private var isCompact: Bool {
        // Setup / Tasks replace the detail area and need the full width.
        if showSetup || showTasks { return false }
        // The AI panel needs the roomy detail area, so opening it expands.
        if showAI { return false }
        // Consent is presented over the full transcript surface.
        if pendingRecordingStart != nil { return false }
        // Glossary suggestions / all-terms, the template builder and a note's tasks
        // dock on the right, needing a wide window.
        if !pendingCandidates.isEmpty || showAllTerms || showTemplates || showNoteTasks {
            return false
        }
        if capture.isActive { return false }
        // Tapping New opens the expanded blank compose view, not the compact rail.
        if composingNew { return false }
        switch selectionKind {
        case .home, .tasks, .dictation, .templates, .session: return false
        case .live: return capture.entries.isEmpty
        }
    }

    private var isViewingSaved: Bool {
        if case .session = (selection ?? .liveCurrent) { return true }
        return false
    }

    /// The note's own ask bar floats at the foot of the panes whenever there's a note
    /// to ask about and room to ask in — a saved one or the meeting being recorded,
    /// which is when "what did they just say?" gets asked. Where it shows it stands in
    /// for the toolbar's chat glyph; two doors to one conversation would only compete.
    /// Consent hides the bar for a moment. The toolbar glyph stays hidden too.
    private var noteOwnsAsk: Bool {
        !isCompact && !showSetup && !showTasks && engine.isAvailable
    }

    private var showsInlineAsk: Bool {
        noteOwnsAsk && pendingRecordingStart == nil
    }

    /// The saved note currently in view (drives the AI panel's `@ current note`
    /// scope); nil on the live/idle view.
    private var selectedSavedURL: URL? {
        if case .session(let url) = (selection ?? .liveCurrent) { return url }
        return nil
    }

    private var selectedEnhanceTemplate: EnhanceTemplate? {
        if let id = UUID(uuidString: selectedEnhanceTemplateID),
           let template = enhanceTemplates.templates.first(where: { $0.id == id }) {
            return template
        }
        return enhanceTemplates.overview
    }

    private var selectedEnhanceTemplateName: String {
        if let template = selectedEnhanceTemplate {
            let name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "Untitled Template" : name
        }
        return "Overview"
    }

    /// Title for the sidebar row of a new recording, before or after its file exists.
    private var recordingSidebarTitle: String {
        let title = capture.currentTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { return title }
        if let url = store.liveURL {
            return url.deletingPathExtension().lastPathComponent
        }
        return "Recording"
    }

    /// The system toggle animates the column. Writing it with animations off makes the sidebar snap.
    private var snappedColumnVisibility: Binding<NavigationSplitViewVisibility> {
        Binding(
            get: { columnVisibility },
            set: { newValue in
                let window = NSApp.keyWindow ?? NSApp.mainWindow
                let held = window?.frame
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    columnVisibility = newValue
                }
                // The split view adds the sidebar's width to the window. Put the
                // frame back so the note gives up the space instead.
                guard !isCompact, let held, let window else { return }
                func restore() {
                    guard window.frame.width > held.width + 1 else { return }
                    if window.minSize.width > held.width {
                        window.minSize = NSSize(
                            width: min(held.width, WindowSizer.minimumWidth),
                            height: window.minSize.height)
                    }
                    window.setFrame(held, display: true, animate: false)
                }
                DispatchQueue.main.async {
                    restore()
                    DispatchQueue.main.async { restore() }
                }
            }
        )
    }

    private var navigationContent: some View {
        NavigationSplitView(columnVisibility: snappedColumnVisibility) {
            Sidebar(store: store,
                    search: search,
                    notesSync: notesSync,
                    nav: nav,
                    notesSyncEnabled: notesSyncEnabled,
                    notesSyncAccount: notesSyncAccount,
                    isRecording: capture.isActive,
                    isNewRecording: capture.isActive && capture.appendTarget == nil,
                    recordingURL: capture.isActive ? (capture.appendTarget ?? store.liveURL) : nil,
                    recordingTitle: recordingSidebarTitle,
                    onNoteMoved: { old, new in
                        glossary.noteMoved(from: old, to: new)
                        engine.noteConversationMoved(from: old, to: new)
                    },
                    onNoteDeleted: { url in
                        glossary.noteDeleted(url)
                        engine.forgetNoteConversation(url)
                    },
                    onNewNote: newNote,
                    onOpenSeries: { url in
                        showTasks = false
                        showSetup = false
                        pane = .notes
                        nav.item = .session(url)
                    })
                .modifier(SidebarColumnWidth(compact: isCompact))
                .background {
                    // Light mode is a plain white column. Dark keeps the dimmed
                    // sidebar material so the list still separates from the note.
                    if scheme == .dark {
                        VisualEffectView(material: .sidebar)
                            .overlay(Color.black.opacity(0.28))
                            .ignoresSafeArea()
                    } else {
                        Color.white.ignoresSafeArea()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .threadSeriesNeedsSummary)) { note in
                    guard let request = note.object as? SeriesSummaryRequest else { return }
                    SeriesSummaryCoordinator.shared.schedule(request, engine: engine, store: store)
                }
                .allowsHitTesting(pendingRecordingStart == nil)
                .accessibilityHidden(pendingRecordingStart != nil)
                // Compact: the search button takes the toggle's spot instead.
                .modifier(RemoveSidebarToggle(active: isCompact))
        } detail: {
            NoteDetailHost(nav: nav) { _ in
                notePage
            }
            .toolbar { detailToolbar }
            .background {
                NoteSelectionRelay(nav: nav, onChange: applySelectionChange)
            }
            .navigationSplitViewColumnWidth(
                min: WindowSizer.minimumWidth - SidebarColumnWidth.expandedWidth,
                ideal: WindowSizer.pageWidth - SidebarColumnWidth.expandedWidth)
        }
        .animation(nil, value: columnVisibility)
    }

    /// The note, Home, or Tasks. Rebuilt when the open row changes. The sidebar
    /// and toolbar stay up, because they are not inside this host.
    private var notePage: some View {
        HStack(spacing: 0) {
            noteColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if dockedColumnWidth > 0 {
                dockedColumn
                    .frame(width: dockedColumnWidth)
                    .transition(.identity)
            }
        }
        .animation(nil, value: dockedColumnWidth)
        .pageGlassBackground()
    }

    /// The note. Consent and an open chat thread blur the page inside the note.
    /// This lighter veil is only the older Ask panel. Tasks sits beside this.
    private var noteColumn: some View {
        detail
            .blur(radius: showAI ? 7 : 0)
            .animation(.easeInOut(duration: 0.2), value: showAI)
            .overlay {
                if let pendingRecordingStart {
                    RecordingConsentPanel(
                        onConfirm: {
                            confirmRecordingStart(pendingRecordingStart)
                        },
                        onCancel: cancelRecordingStart
                    )
                    .transition(.opacity)
                } else if showAI {
                    AIPanel(isPresented: $showAI, engine: engine, store: store,
                            currentNoteURL: selectedSavedURL,
                            seed: $askSeed,
                            onOpenNote: { url in
                                nav.item = .session(url)
                                showAI = false
                            },
                            onCommitImport: { commit in
                                guard let url = store.importReviewed(
                                    title: commit.title, date: commit.date,
                                    entries: commit.entries, notes: commit.notes
                                ) else { return nil }
                                pane = commit.entries.isEmpty ? .notes : .transcript
                                nav.item = .session(url)
                                showAI = false
                                if !commit.entries.isEmpty {
                                    let transcript = commit.spoken
                                    let template = selectedEnhanceTemplate?.instructions
                                    Task { @MainActor in
                                        await self.summarizeStoppedNote(
                                            url: url, notes: "", transcript: transcript,
                                            existingTasks: [], template: template,
                                            allowCanvas: false)
                                    }
                                }
                                return url
                            })
                    .transition(.opacity)
                }
            }
            // The top fade reaches up under the toolbar. Clip it to the card so
            // a square cover cannot cut through the rounded top or wash the
            // tasks column. Top and bottom only: ignoring the trailing edge is
            // what slides the note underneath that column.
            .mask {
                RoundedRectangle(cornerRadius: DetailPanel.radius, style: .continuous)
                    .padding(DetailPanel.insets)
                    .ignoresSafeArea(edges: [.top, .bottom])
            }
    }

    /// The trailing column: the template builder, or the glossary's suggestions and
    /// all-terms list. One at a time — `openTemplates` / `openGlossary` / `askAI`
    /// close each other, since they all want this same slot.
    @ViewBuilder private var dockedColumn: some View {
        dockedColumnContent
            .frame(maxHeight: .infinity, alignment: .top)
            .background {
                // Same card as the note: the liquid-glass page shows in the
                // margin, and the top, bottom, and window edge line up with it.
                // Leading stays flush so the gutter is only the note's own.
                DetailPanel.surface
                    .padding(EdgeInsets(
                        top: DetailPanel.top,
                        leading: 0,
                        bottom: DetailPanel.bottom,
                        trailing: DetailPanel.trailing))
                    .ignoresSafeArea(edges: [.top, .bottom])
            }
    }

    private var requestedDock: DockedKind? {
        if showNoteTasks, selectedSavedURL != nil { return .tasks }
        if showTemplates { return .templates }
        if showAllTerms || !pendingCandidates.isEmpty { return .glossary }
        return nil
    }

    @ViewBuilder private var dockedColumnContent: some View {
        switch requestedDock {
        case .tasks:
            if let url = selectedSavedURL {
                NoteTasksPanel(url: url, store: store, onClose: closeNoteTasks)
            }
        case .templates:
            EnhanceTemplatePanel(
                templates: enhanceTemplates,
                selectedID: $selectedEnhanceTemplateID,
                editingID: $editingEnhanceTemplateID,
                onClose: closeTemplates)
        case .glossary:
            GlossaryPanel(mode: showAllTerms ? .allTerms : .suggestions,
                          candidates: $pendingCandidates,
                          glossary: glossary,
                          currentNoteURL: selectedSavedURL,
                          onClose: closeGlossary)
        case nil:
            EmptyView()
        }
    }

    /// How far the Transcript / Notes switcher shifts so it stays over the note
    /// once a column is docked. The toolbar centers that control on the detail,
    /// which includes the column, so half the column brings it back onto the note.
    private var noteToolbarShift: CGFloat {
        guard dockedColumnWidth > 0 else { return 0 }
        return -dockedColumnWidth / 2
    }

    /// Transcribe is laid out just left of the close button. Shifting by the
    /// column width lands it on the note/tasks seam; pulling back 32pt leaves
    /// it inside the note's top-right corner.
    private var middleCornerShift: CGFloat {
        guard dockedColumnWidth > 0 else { return 0 }
        return -dockedColumnWidth + 32
    }

    /// Width the docked column takes, gutter included. The toolbar lays its items out
    /// across the whole window, so the ones that belong to the note shift by this to
    /// stay over the note rather than stranded above the panel.
    private var dockedColumnWidth: CGFloat {
        switch requestedDock {
        case .tasks: return NoteTasksPanel.width + DetailPanel.trailing
        case .templates: return EnhanceTemplatePanel.width + DetailPanel.trailing
        case .glossary: return GlossaryPanel.width + DetailPanel.trailing
        case nil: return 0
        }
    }

    private var presentedContent: some View {
        navigationContent
            .toolbarBackground(.hidden, for: .windowToolbar)
            .background(WindowConfigurator())
            // Compact pins both dimensions. Expanded opens as an A4 page while it
            // is still the short rail height, then keeps a height the user dragged.
            .background(WindowSizer(targetWidth: isCompact ? WindowSizer.compactWidth : WindowSizer.pageWidth,
                                    targetHeight: isCompact ? WindowSizer.compactHeight : nil,
                                    pageHeight: isCompact ? nil : WindowSizer.pageHeight))
            .background(SidebarToggleBezel(hidden: liquidGlass,
                                           visibility: columnVisibility))
            // One width floor for the expanded window, sidebar open or closed.
            // pageWidth is only the size a note opens at. This drives the window
            // minimum via `.windowResizability(.contentMinSize)`.
            .frame(minWidth: isCompact ? WindowSizer.compactWidth : WindowSizer.minimumWidth,
                   maxWidth: .infinity, maxHeight: .infinity)
            // Hidden ⌘F trigger.
            .background(
                Button("", action: activateSearch)
                    .keyboardShortcut("f", modifiers: .command)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            )
            // Hidden ⌘L trigger: opens and focuses the note's ask bar.
            .background(
                Button("") { askFocusTick += 1 }
                    .keyboardShortcut("l", modifiers: .command)
                    .disabled(!showsInlineAsk)
                    .opacity(0)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            )
    }

    var body: some View {
        presentedContent
        .onChange(of: appColorScheme) { _, _ in
            AppAppearance.applyColorScheme()
            NotchController.shared.refresh()
        }
        .onChange(of: notchEnabled) { _, enabled in
            NotchController.shared.setEnabled(enabled)
        }
        .onChange(of: liquidGlass) { _, _ in
            NotchController.shared.refresh()
        }
        .onChange(of: notchModel.recordToggleTick) { _, _ in
            if capture.isActive { capture.stop() }
        }
        .onChange(of: notchModel.confirmRecordTick) { _, _ in
            // Consent was given in the notch, so start directly rather than
            // presenting the main-window consent again.
            nav.item = .liveCurrent
            pane = .transcript
            confirmRecordingStart(.newSession)
        }
        .onChange(of: notchModel.badgeShowsConsent) { _, show in
            if show { warmConsentCapture() }
        }
        .onChange(of: notchModel.mode) { _, mode in
            if case .consent = mode { warmConsentCapture() }
        }
        .onChange(of: isCompact) { _, compact in
            if compact { columnVisibility = .all }
        }
        .onChange(of: capture.isActive) { _, active in
            // A recording that saved nothing used to fall through to the empty
            // rail, which reads as the window having died.
            guard !active, nav.item == .liveCurrent, capture.entries.isEmpty,
                  !composingNew, pendingRecordingStart == nil else { return }
            nav.item = .home
        }
        .onChange(of: search.isActive) { _, active in
            // Search filters the sidebar list, so make sure it's visible, and
            // refresh the index the moment search opens.
            if active {
                columnVisibility = .all
                search.rebuild(from: indexFiles)
            }
        }
        .onReceive(store.$groups) { _ in
            search.rebuild(from: indexFiles)
            if showAI { engine.rebuild(from: indexFiles) }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadOpenStartedMeeting)) { note in
            guard let url = note.object as? URL else { return }
            showTasks = false
            tasksReturnSelection = nil
            showSetup = false
            setupReturnSelection = nil
            pane = .transcript
            nav.item = .session(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadSessionDidPersist)) { note in
            guard notesSyncEnabled, notesSync.folderReady else { return }
            guard let url = note.object as? URL else { return }
            notesSync.scheduleUpsert(at: url, store: store, account: notesSyncAccount)
        }
        .onChange(of: showAI) { _, open in
            // Opening Ask: make sure the embedding index is current and re-check
            // whether the on-device model is available.
            if open {
                engine.refreshAvailability()
                engine.rebuild(from: indexFiles)
                engine.prewarm()
            }
        }
        // Warm the model when a saved note opens so hitting Enhance isn't a cold
        // start.
        .onAppear(perform: configureApp)
        .task {
            languageChoices = await NoteLanguages.choices()
        }
    }

    /// The notepad button asked to show the recording. Selection's own change
    /// would otherwise open a saved note on Notes.
    @State private var openingRecordingNote = false

    /// Runs when the open row changes. Writing the same flags again does not
    /// rebuild the window, so note-to-note only swaps the page.
    private func applySelectionChange(_ oldValue: SidebarItem?, _ newValue: SidebarItem?) {
        loadExtraLanguages(for: newValue)
        let kind = NoteNavigation.kind(of: newValue)
        if kind != selectionKind { selectionKind = kind }
        // Glossary suggestions belong to the note that produced them. Close
        // the inbox before a different note can become the apply/dismiss target.
        // The all-terms list stays: it belongs to no note, and closing Setup
        // restores a selection, which would otherwise shut it as it opened.
        pendingCandidates = []
        notesSync.lastError = nil
        // Opening a saved note ends the "new note" compose state, so a later
        // return to idle collapses to the compact window as usual.
        if newValue == .tasks, oldValue != .tasks {
            tasksReturnSelection = oldValue
            composingNew = false
            showSetup = false
            setupReturnSelection = nil
            showAI = false
            showTasks = true
        }
        if case .session(let url) = newValue {
            composingNew = false
            showSetup = false
            setupReturnSelection = nil
            showTasks = false
            tasksReturnSelection = nil
            pane = openingRecordingNote && store.seriesDisplayName(of: url) == nil ? .transcript : .notes
            openingRecordingNote = false
        }
        if newValue == .liveCurrent, capture.isActive {
            pane = .transcript
        }
        if newValue == .dictation {
            composingNew = false
            showSetup = false
            setupReturnSelection = nil
            showTasks = false
            tasksReturnSelection = nil
            showAI = false
        }
        if newValue == .home || newValue == .templates {
            composingNew = false
            showSetup = false
            setupReturnSelection = nil
            showTasks = false
            tasksReturnSelection = nil
            showAI = false
            showTemplates = false
            showAllTerms = false
        }
        if oldValue == .templates, newValue != .templates {
            editingEnhanceTemplateID = nil
        }
        // Drop the autofocus flag once the user moves to a different note.
        if case .session(let u) = newValue, u != justPromotedURL { justPromotedURL = nil }
    }

    /// Fresh window, nothing transcribing: open on Home. Not while a start or
    /// the consent screen is in progress, or the record button looks like it died.
    private func showHomeIfIdle() {
        guard !capture.isActive, !capture.isStarting, pendingRecordingStart == nil else { return }
        nav.item = .home
        showTasks = false
        showSetup = false
        composingNew = false
    }

    /// Notepad button during a recording: open the note being written, on the
    /// transcript. An append opens that saved note. A new recording opens the live one.
    private func revealRecordingNote() {
        guard notchModel.revealRecordingNote, capture.isActive else { return }
        openingRecordingNote = capture.appendTarget != nil
        showAI = false
        showSetup = false
        showTasks = false
        showNoteTasks = false
        composingNew = false
        if let url = capture.appendTarget {
            nav.item = .session(url)
        } else {
            nav.item = .liveCurrent
        }
        pane = .transcript
        notchModel.revealRecordingNote = false
    }

    private func configureApp() {
        liquidGlass = true
        if selectedEnhanceTemplateID.isEmpty, let id = enhanceTemplates.overviewID {
            selectedEnhanceTemplateID = id.uuidString
        }
        AppAppearance.applyColorScheme()
        NotchController.shared.attach(capture: capture, engine: engine, store: store)
        NotchController.shared.setEnabled(notchEnabled)
        // Live spelling correction: learned glossary terms self-correct in the
        // transcript as it streams in.
        capture.correct = { glossary.correctMeeting($0, extraLanguageIDs: capture.peerLocaleIDs) }
        DictationNotchSession.shared.correct = { text, learn in
            glossary.hear(text, learn: learn)
        }
        DictationNotchSession.shared.stripFillers = { glossary.stripFillers(from: $0) }
        DictationNotchSession.shared.learnSpelling = { spoken, spelled in
            guard Glossary.isEnabled else { return }
            guard spoken.caseInsensitiveCompare(spelled) != .orderedSame else { return }
            glossary.accept(GlossaryCandidate(
                canonical: spelled,
                variant: spoken,
                count: 1,
                contexts: []
            ))
        }
        search.rebuild(from: indexFiles)
        loadExtraLanguages()
        showHomeIfIdle()
        revealRecordingNote()
        capture.onFinish = { title, entries, notes in
            // Appending into an existing session: rebuild that file as
            // existing + a new timed segment. No new file, and no auto-enhance
            // (the user re-enhances manually so edited notes aren't clobbered).
            if let target = capture.appendTarget {
                store.appendSegment(to: target,
                                    base: capture.appendBaseTranscript ?? "",
                                    entries: entries,
                                    start: capture.startedAt ?? Date(),
                                    end: Date())
                store.applyTextTransform({ glossary.correctMeeting($0, extraLanguageIDs: capture.peerLocaleIDs) }, to: target)
                NotificationCenter.default.post(name: .threadSessionDidPersist, object: target)
                // Another recording on a note that already exists. Summarize it
                // and create or update that note's canvas.
                guard !entries.isEmpty else { return }
                let templateInstructions = selectedEnhanceTemplate?.instructions
                let spoken = glossary.correctMeeting(Self.spokenTranscript(entries), extraLanguageIDs: capture.peerLocaleIDs)
                Task { @MainActor in
                    await self.summarizeStoppedNote(url: target,
                                                    notes: store.loadNotes(target),
                                                    transcript: spoken,
                                                    existingTasks: store.loadTasks(target),
                                                    template: templateInstructions,
                                                    allowCanvas: true)
                }
                return
            }
            let started = capture.startedAt
            guard let url = store.finishLive(title: title, entries: entries, notes: notes,
                                             start: started, end: Date()) else { return }
            nav.item = .session(url)
            pane = .transcript
            composingNew = false
            // Clean the freshly-stored transcript with everything learned so
            // far, so the saved record (not just the summary) reads correctly.
            let extras = capture.peerLocaleIDs
            store.applyTextTransform({ glossary.correctMeeting($0, extraLanguageIDs: extras) }, to: url)
            // Auto-enhance the just-finished session's notes in the background.
            guard !entries.isEmpty else { return }
            let transcript = glossary.correctMeeting(Self.spokenTranscript(entries), extraLanguageIDs: extras)
            let templateInstructions = selectedEnhanceTemplate?.instructions
            let keptTasks = store.loadTasks(url)
            Task { @MainActor in
                await self.summarizeStoppedNote(url: url,
                                                notes: notes,
                                                transcript: transcript,
                                                existingTasks: keptTasks,
                                                template: templateInstructions,
                                                allowCanvas: true)
            }
        }
        capture.onAutosave = { title, entries, notes in
            // Crash-safety autosave. For an append, rewrite the target file as
            // base + the in-progress segment (end unknown → nil) each tick.
            if let target = capture.appendTarget {
                store.appendSegment(to: target,
                                    base: capture.appendBaseTranscript ?? "",
                                    entries: entries,
                                    start: capture.startedAt ?? Date(),
                                    end: nil)
            } else {
                store.autosaveLive(title: title, entries: entries, notes: notes,
                                   start: capture.startedAt, end: nil)
            }
        }
        notesSync.refreshLinkedOnOpen(store: store, account: notesSyncAccount,
                                      isRecording: capture.isActive)
    }

    /// Speaker lines for a recording that just stopped.
    private static func spokenTranscript(_ entries: [TranscriptEntry]) -> String {
        entries.map { entry -> String in
            if let name = entry.speakerName,
               !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return "\(name): \(entry.text)"
            }
            return "\(entry.speaker.rawValue): \(entry.text)"
        }.joined(separator: "\n")
    }

    /// Writes the summary, then creates or updates the Slack canvas.
    private func summarizeStoppedNote(url: URL, notes: String, transcript: String,
                                      existingTasks: [TaskItem], template: String?,
                                      allowCanvas: Bool) async {
        SlackNoteActivity.beginSummary(url)
        defer { SlackNoteActivity.endSummary(url) }
        isEnhancing = true
        let personal = UserDefaults.standard.bool(forKey: AppSettings.personalTasksEnabledKey)
        let enhanced = await engine.enhance(
            notes: notes,
            transcript: transcript,
            customInstructions: template,
            extractTasks: !personal
        )
        isEnhancing = false
        guard let enhanced else { return }
        let split = SessionStore.splitActionItems(from: enhanced.notesMarkdown)
        let merged: [TaskItem]
        if personal {
            merged = await PersonalTaskLibrary.shared.checklist(
                existing: existingTasks,
                transcript: transcript,
                noteURL: url,
                store: store
            )
        } else {
            merged = SessionStore.mergeTasks(
                new: split.tasks + (enhanced.actionItems ?? []),
                existing: existingTasks
            )
        }
        store.saveNotesAndTasks(url, notes: split.notes, tasks: merged)
        NotificationCenter.default.post(name: .threadTasksDidChange, object: url)
        let title = url.deletingPathExtension().lastPathComponent
        await SlackCanvasPush.followUp(url: url, title: title, summary: split.notes,
                                       store: store, allowCreate: allowCanvas)
    }

    /// Flattened file list handed to the search index.
    private var indexFiles: [(url: URL, folder: String, date: Date)] {
        store.groups.flatMap { group in
            group.files.map {
                (url: $0.url, folder: store.isInbox(group.folderURL) ? "" : group.name, date: $0.modified)
            }
        }
    }

    private func activateSearch() {
        columnVisibility = .all
        search.rebuild(from: indexFiles)
        search.activate()
    }

    /// Toggle search from a button: opening always reveals the sidebar (so the
    /// search bar is visible even when the sidebar was collapsed) and rebuilds
    /// the index; closing just deactivates.
    private func toggleSearch() {
        if search.isActive {
            search.deactivate()
        } else {
            activateSearch()
        }
    }

    @ViewBuilder private var detail: some View {
        Group {
            if nav.item == .tasks || showTasks {
                tasksDetail
            } else if nav.item == .dictation {
                dictationDetail
            } else if showSetup {
                setupDetail
            } else if nav.item == .home {
                homeDetail
            } else if nav.item == .templates {
                TemplatesLibrary(templates: enhanceTemplates,
                                 selectedID: $selectedEnhanceTemplateID,
                                 editingID: $editingEnhanceTemplateID)
            } else {
                sessionDetail
            }
        }
        .background {
            MeetingNotchBridge(meetings: meetings, notch: notchModel,
                               onRevealRecording: revealRecordingNote)
        }
    }

    @AppStorage("thread.hasSeenOnboarding") private var hasSeenOnboarding = false
    @AppStorage("thread.lastSeenRelease") private var lastSeenRelease = ""

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0.02"
    }

    private func dismissReleaseNotes() {
        lastSeenRelease = appVersion
    }

    /// Creates the practice note and opens it. Onboarding counts as finished
    /// only after that note exists, so a failed save leaves the last step up.
    private func openOnboardingNote() {
        showTasks = false
        tasksReturnSelection = nil
        showSetup = false
        capture.newSession()
        guard let url = store.createEmptyNote() else { return }
        hasSeenOnboarding = true
        blankNoteURL = url
        justPromotedURL = url
        practiceNoteURL = url
        pane = .notes
        composingNew = false
        nav.item = .session(url)
    }

    /// Home. The greeting and the five-session list stay put; the paragraph
    /// under the name is a separate summary of those five lines. A first-run
    /// setup, then the release page, replaces that until each is finished.
    @ViewBuilder private var homeDetail: some View {
        if !hasSeenOnboarding {
            OnboardingFlow(name: greetingName, onOpenNote: openOnboardingNote)
                .task { columnVisibility = .detailOnly }
        } else if lastSeenRelease != appVersion {
            HomeIntroPage(version: appVersion, onDone: dismissReleaseNotes)
        } else {
            homeLibrary
        }
    }

    private var homeLibrary: some View {
        GeometryReader { geo in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Hi \(greetingName),")
                            .font(.system(size: 28, weight: .bold))
                        Text(homeOverview.isEmpty ? " " : homeOverview)
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        if !calendar.isConnected {
                            connectCalendarPill
                                .padding(.top, 6)
                        }
                    }
                    .frame(width: geo.size.width * 0.8, alignment: .leading)

                    if calendar.isConnected {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Today")
                                .font(.system(size: 13, weight: .semibold))
                            TimelineView(.periodic(from: .now, by: 30)) { _ in
                            if let error = calendar.lastError, calendar.events.isEmpty {
                                Text(error)
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            } else if calendar.includedCount == 0 {
                                Text("No calendars are selected.")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            } else if remainingToday.isEmpty {
                                Text(callsToday.isEmpty ? "Nothing on your calendar today." : "Nothing else today.")
                                    .font(.system(size: 13))
                                    .foregroundStyle(.secondary)
                            } else {
                                todayEvents
                            }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    if !homeMeetings.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Recent Meetings")
                                .font(.system(size: 13, weight: .semibold))
                            recentSessionsList
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.leading, 32)
                .padding(.trailing, 28)
                .padding(.top, 4)
                .padding(.bottom, 8)
            }
            .contentMargins(.bottom, 58, for: .scrollContent)
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y > 12
            } action: { _, scrolled in
                homeScrolledFromTop = scrolled
            }
            .overlay(alignment: .top) {
                if homeScrolledFromTop {
                    HomeEdgeFade(edge: .top)
                        .frame(height: 48)
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottom) {
                HomeEdgeFade(edge: .bottom)
                    .frame(height: 40)
            }
            .overlay(alignment: .bottom) {
                homeAskBar
                    .padding(.bottom, 12)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .clippedToDetailPanel()
        .detailPanelBackground()
        .navigationTitle("")
        .task(id: recentSessionsKey) { await loadHome() }
        .task { await calendar.refreshEvents() }
    }

    /// Same outline capsule as the note chips. Shown until Calendar is connected.
    private var connectCalendarPill: some View {
        Button(action: calendar.connect) {
            HStack(spacing: 5) {
                Text("📅")
                Text("Connect")
                    .font(.system(size: 13))
            }
            .modifier(OutlineChip())
            .background {
                if hoveringCalendarConnect {
                    Capsule().fill(Color.primary.opacity(0.06))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(calendar.isBusy)
        .onHover { hoveringCalendarConnect = $0 }
        .accessibilityLabel("Connect calendar")
    }

    /// First word of the Mac account name, for the Home greeting.
    private var greetingName: String {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        let first = full.split(separator: " ").first.map(String.init) ?? ""
        return first.isEmpty ? "there" : first
    }

    /// Changes when the library's files change, not when we sort them.
    private var recentSessionsKey: String {
        store.groups
            .flatMap(\.files)
            .map(\.url.path)
            .sorted()
            .joined(separator: "\n")
    }

    /// Today's events that have a video call.
    private var callsToday: [CalendarEventItem] {
        calendar.events.filter { $0.join != nil }
    }

    /// Calls happening now or still to come. Ended ones, and events with no video link, stay off Home.
    private var remainingToday: [CalendarEventItem] {
        let now = Date()
        return callsToday.filter { $0.end > now }
    }

    private var todayEvents: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(remainingToday.enumerated()), id: \.element.id) { index, event in
                if index > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.12))
                        .frame(height: 1)
                }
                HomeCalendarEventRow(
                    event: event,
                    expanded: expandedCalendarEventID == event.id,
                    toggle: {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            expandedCalendarEventID = expandedCalendarEventID == event.id ? nil : event.id
                        }
                    },
                    onJoin: { joinCalendar(event) },
                    onTakeNotes: { takeNotesCalendar(event) }
                )
            }
        }
    }

    /// One list. Newest meeting on top, the one before it underneath.
    private var recentSessionsList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(homeMeetings.enumerated()), id: \.element.id) { index, meeting in
                if index > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.12))
                        .frame(height: 1)
                }
                Button {
                    pane = .notes
                    nav.item = .session(meeting.url)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(meeting.title)
                                .font(.system(size: 13, weight: .semibold))
                                .lineLimit(1)
                            Spacer(minLength: 8)
                            Text(meeting.when.formatted(date: .abbreviated, time: .shortened))
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .lineLimit(1)
                        }
                        Text(meeting.line)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func loadHome() async {
        let files = store.groups.flatMap(\.files).filter { !$0.isSeriesDocument }.map {
            (url: $0.url, title: $0.title, modified: $0.modified)
        }
        let seriesTag = SessionStore.seriesTag
        let meetings = await Task.detached(priority: .utility) { () -> [HomeMeeting] in
            files.compactMap { file in
                let text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
                if text.contains(seriesTag) { return nil }
                let when = HomeCopy.meetingDate(in: text, title: file.title) ?? file.modified
                let line = HomeCopy.firstSentence(in: SessionStore.components(of: text).notes)
                return HomeMeeting(
                    url: file.url,
                    title: file.title,
                    when: when,
                    line: line.isEmpty ? file.title : line
                )
            }
            .sorted { $0.when > $1.when }
            .prefix(5)
            .map { $0 }
        }.value
        if Task.isCancelled { return }
        homeMeetings = meetings
        await loadHomeOverview(meetings)
    }

    /// A second pass: one paragraph about the five lines, not the lines themselves.
    private func loadHomeOverview(_ meetings: [HomeMeeting]) async {
        guard !meetings.isEmpty else {
            homeOverview = "Sessions you save will show up here."
            return
        }
        let lines = meetings.map {
            "\($0.title), \($0.when.formatted(date: .abbreviated, time: .shortened)): \($0.line)"
        }
        if let summary = await engine.summarizeRecentSessions(lines), !Task.isCancelled {
            homeOverview = summary
        } else if !Task.isCancelled {
            homeOverview = "Your last \(meetings.count) sessions are listed below."
        }
    }

    /// The ask field on Home. The suggestions sit above it until a conversation
    /// starts. The conversation still opens in the panel above it.
    private var homeAskBar: some View {
        VStack(spacing: 8) {
            if !showAI {
                homeSuggestions
                homeAskField
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var homeSuggestions: some View {
        HStack(spacing: 6) {
            homeSuggestion("Import transcript") {
                askSeed = AIPanel.importPrompt
                showAI = true
            }
            homeSuggestion("Open tasks") {
                askSeed = AIPanel.tasksPrompt
                showAI = true
            }
            homeSuggestion("Recent decisions") {
                askSeed = AIPanel.decisionsPrompt
                showAI = true
            }
        }
    }

    private func homeSuggestion(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .glassEffect(AppAppearance.glass(), in: .capsule)
                .overlay {
                    Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
    }

    private var homeAskField: some View {
        HStack(spacing: 10) {
            AIInputField(text: $homeAsk,
                         placeholder: "Ask anything",
                         focusTick: homeAskFocus,
                         onSubmit: submitHomeAsk,
                         onBackspaceEmpty: {},
                         onFocus: { homeAskFocused = true },
                         onBlur: {
                             DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
                                 homeAskFocused = false
                             }
                         })
            Button(action: submitHomeAsk) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(homeAsk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            .opacity(homeAsk.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.4 : 1)
        }
        .frame(width: NoteAskBar.width)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .glassEffect(AppAppearance.glass(interactive: true), in: .capsule)
        .frame(maxWidth: .infinity)
    }

    private func submitHomeAsk() {
        let text = homeAsk.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        homeAsk = ""
        homeAskFocused = false
        askSeed = text
        showAI = true
    }

    /// The central Tasks surface — all tasks across every note, grouped by
    /// folder → note. Styled like Setup: a scrollable `.detailPanelBackground()`
    /// panel with a back chevron in the toolbar.
    private var tasksDetail: some View {
        AllTasksView(store: store,
                     hideCompleted: taskFilter == .open,
                     onOpenNote: openNoteFromTasks)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clippedToDetailPanel()
            .detailPanelBackground()
            .navigationTitle("")
            .onExitCommand(perform: closeTasks)
    }

    /// The last five dictation lines. Same page shape as Tasks, with Copy on each row.
    private var dictationDetail: some View {
        DictationList()
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .clippedToDetailPanel()
            .detailPanelBackground()
            .navigationTitle("")
    }

    /// The Setup surface — a liquid-glass panel styled like the Glossary panel:
    /// a `.glassEffect(.regular)` card at corner radius 20 with a 12px margin.
    /// The backdrop keeps the surrounding margin from showing through. Empty
    /// content for now.
    private var setupDetail: some View {
        ScrollView {
            setupContent
                .padding(.horizontal, 24)
                .padding(.top, 16)
                .padding(.bottom, 24)
                .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .clippedToDetailPanel()
        .detailPanelBackground()
        .navigationTitle("")
        .onExitCommand(perform: closeSetup)
    }


    @ViewBuilder private var setupContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("Appearance")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Theme")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Follow your Mac's light or dark setting, or keep Thread on one of them.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Picker("Theme", selection: $appColorScheme) {
                    ForEach(AppColorScheme.allCases) { option in
                        Text(option.label).tag(option)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(AppAppearance.glass(), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
            }

            Text("Meeting Context")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            MeetingContextCard()

            Text("Bring Your Own Keys")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            BringYourOwnLLMSettings()

            Text("Integration")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            notesSyncSettings

            Text("Context")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 8) {
                Text("Your Names")
                    .font(.system(size: 13, weight: .semibold))
                TextField("e.g. James, Jim", text: $yourNames)
                    .textFieldStyle(.roundedBorder)
                Text("Names people may use for you. Thread uses them to recognize your action items and understand when a conversation refers to you.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(AppAppearance.glass(), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
            }

            Text("Session Naming")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)
                .textCase(.uppercase)

            VStack(alignment: .leading, spacing: 8) {
                Text("Automatic Name")
                    .font(.system(size: 13, weight: .semibold))
                TextField(
                    AppSettings.defaultSessionNamingTemplate,
                    text: $sessionNamingTemplate
                )
                .textFieldStyle(.roundedBorder)
                Text("Names future sessions automatically. Use {date} and {time}; you can still rename any session later.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("Preview: \(SessionStore.sessionNamePreview(template: sessionNamingTemplate))")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .glassEffect(AppAppearance.glass(), in: .rect(cornerRadius: 14))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
            }

        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var notesSyncSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Image(systemName: NotesSyncController.uploadSymbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Apple Notes")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    Text("View sessions in Apple Notes. Thread copies them into a Thread folder so you can read them on your phone. Notes is a viewer, not a second editor.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("With Apple Notes sync, no recording files are sent. Thread creates the note, or updates it, when you stop a session or save a summary or tasks. Anything you type in Notes is replaced the next time Thread copies.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("Thread turns the task lines into real Notes checkboxes. This needs Full Disk Access for Thread, under System Settings › Privacy & Security › Full Disk Access. That permission lets an app read files macOS normally keeps private. Thread uses it for one file, the Notes database, and only to mark the tasks in the note it just copied. Thread quits Notes after copying so those checkboxes stay saved. Open Notes again to see the circles.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 16)
                Toggle("Copy to Notes", isOn: $notesSyncEnabled)
                    .labelsHidden()
                    .toggleStyle(SetupToggleStyle())
            }

            if notesSyncEnabled {
                Divider().opacity(0.35)

                HStack(spacing: 16) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Folder location")
                            .font(.system(size: 13, weight: .semibold))
                        Text("iCloud appears on your iPhone. On My Mac stays on this computer.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 16)
                    Picker("Notes account", selection: $notesSyncAccount) {
                        Text(NotesAccount.iCloud.label).tag(NotesAccount.iCloud.rawValue)
                        Text(NotesAccount.onMyMac.label).tag(NotesAccount.onMyMac.rawValue)
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .fixedSize()
                    .onChange(of: notesSyncAccount) { _, _ in
                        notesSync.accountChanged()
                    }
                }

                HStack {
                    if notesSync.folderReady {
                        Label("Folder ready", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.primary)
                    } else {
                        Button(notesSync.isBusy ? "Creating…" : "Create Folder") {
                            notesSync.ensureFolder(account: notesSyncAccount,
                                                   store: store,
                                                   isRecording: capture.isActive)
                        }
                        .controlSize(.small)
                        .disabled(notesSync.isBusy)
                    }
                    Spacer()
                }

                if notesSync.folderReady {
                    Text("Sessions copy automatically when they save, when Thread opens, and when you create the folder. Right-click a session to copy it again.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if let error = notesSync.lastError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(AppAppearance.glass(), in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
        }
    }


    @ViewBuilder private var sessionDetail: some View {
        switch selection ?? .home {
        case .home, .tasks, .templates, .dictation:
            EmptyView()
        case .liveCurrent:
            SessionDetailView(capture: capture,
                              engine: engine,
                              pane: pane,
                              showStartOverlay: isCompact,
                              extraLanguages: extraLanguageIDs,
                              languageChoices: languageChoices,
                              onExtraLanguages: commitExtraLanguages,
                              onStart: startCapture,
                              onLiveNotes: promoteIfNeeded,
                              onSearch: nil,
                              onAI: isCompact ? askAI : nil,
                              onGlossary: nil,
                              onTasks: isCompact ? openTasks : nil,
                              autofocusNotes: composingNew,
                              askURL: store.liveURL,
                              showsAsk: showsInlineAsk,
                              askFocusRequest: askFocusTick,
                              consenting: pendingRecordingStart != nil)
        case .session(let url):
            SavedSessionView(url: url, store: store, pane: pane,
                             capture: capture,
                             engine: engine,
                             glossary: glossary,
                             enhanceTrigger: enhanceTick,
                             enhanceTemplateInstructions: selectedEnhanceTemplate?.instructions,
                             enhanceTemplates: enhanceTemplates,
                             selectedEnhanceTemplateID: $selectedEnhanceTemplateID,
                             enhanceTemplateName: selectedEnhanceTemplateName,
                             insetPanel: !isCompact,
                             isEnhancing: $isEnhancing,
                             autofocusNotes: justPromotedURL == url,
                             blankNoteURL: $blankNoteURL,
                             practice: practiceNoteURL == url,
                             onPracticeDone: { practiceNoteURL = nil },
                             onEnhance: triggerEnhance,
                             onOpenTemplates: { creatingNew in openTemplates(creatingNew: creatingNew) },
                             tasksOpen: showNoteTasks,
                             onToggleTasks: toggleNoteTasks,
                             showsAsk: showsInlineAsk,
                             askFocusRequest: askFocusTick,
                             consenting: pendingRecordingStart != nil,
                             onRename: { newURL in nav.item = .session(newURL) },
                             onOpenNote: { noteURL in
                                 pane = .notes
                                 nav.item = .session(noteURL)
                             },
                             onCandidates: { found in
                                 guard !found.isEmpty else { return }
                                 showAI = false
                                 pendingCandidates = found
                             })
        }
    }

    // Compact idle keeps the toolbar *present but empty* (so the traffic lights
    // stay); Start lives as a glass overlay in the detail. Expanding restores the
    // real items.
    @ToolbarContentBuilder private var detailToolbar: some ToolbarContent {
        if showSetup && pendingRecordingStart == nil {
            ToolbarItem(placement: .navigation) {
                Button(action: closeSetup) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .glassEffect(
                    AppAppearance.glass(interactive: true),
                    in: .circle
                )
                .help("Back to session")
                .accessibilityLabel("Back to session")
            }
            .sharedBackgroundVisibility(.hidden)
        }

        if showTasks && pendingRecordingStart == nil {
            ToolbarItem(placement: .principal) {
                taskFilterSwitcher
                    .offset(y: toolbarGlyphDrop)
            }
            .sharedBackgroundVisibility(.hidden)
        }

        // In Setup / Tasks we hide the record button, the Transcript/Notes
        // switcher, and the enhance + chat buttons — the panel owns the surface.
        if !showSetup
            && !showTasks
            && nav.item != .dictation
            && !isCompact {
            // Centered Transcript / Notes switcher. Half the column, since centring
            // is relative to the whole window: half of what the column takes puts it
            // back in the middle of the note. Home is a blank page, so it has none.
            if showsNoteSwitcher {
                ToolbarItem(placement: .principal) {
                    paneSwitcher
                        .offset(x: noteToolbarShift, y: toolbarGlyphDrop)
                }
                // Own chrome so light mode still has a capsule; the system pill
                // washes out against a light toolbar.
                .sharedBackgroundVisibility(.hidden)
            }
            // Enhance is not here: the template it will use and the button that runs
            // it live under the note's title, in `EnhanceBar`.
            //
            // Chat (Ask AI). Declared before Record so it sits to its left. Only
            // when the note isn't carrying its own ask bar at the foot of the panes.
            if !noteOwnsAsk {
                ToolbarItem(placement: .primaryAction) {
                    Button(action: askAI) {
                        Image(systemName: "message")
                    }
                    .offset(x: middleCornerShift, y: toolbarGlyphDrop)
                    .help("Ask AI")
                }
                .sharedBackgroundVisibility(toolbarPillVisibility)
            }
            // Transcribe stays in a corner: the window's when the note is full
            // width, and the note's own top-right once Tasks takes the window edge.
            if showsNoteRecord {
                ToolbarItem(placement: .primaryAction) {
                    HStack(spacing: 6) {
                        NoteLanguageButton(selected: extraLanguageIDs,
                                           choices: languageChoices,
                                           onChange: commitExtraLanguages)
                        noteRecordButton
                    }
                    .padding(.trailing, 10)
                    .offset(x: middleCornerShift, y: toolbarGlyphDrop)
                }
                .sharedBackgroundVisibility(toolbarPillVisibility)
            }
        }

        if dockedColumnWidth > 0 {
            ToolbarItem(placement: .primaryAction) {
                Button(action: closeDockedColumn) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .offset(y: toolbarGlyphDrop)
                .help("Close panel")
            }
            .sharedBackgroundVisibility(toolbarPillVisibility)
        }
    }

    private func closeDockedColumn() {
        if showNoteTasks {
            closeNoteTasks()
        } else if showTemplates {
            closeTemplates()
        } else {
            closeGlossary()
        }
    }

    /// All / Open, the same capsule as Transcript / Notes.
    @ViewBuilder private var taskFilterSwitcher: some View {
        let options = HStack(spacing: 2) {
            taskFilterOption(.all, "All")
            taskFilterOption(.open, "Open")
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        if liquidGlass {
            options.glassEffect(AppAppearance.glass(), in: .capsule)
        } else {
            options
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .overlay {
                    Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                }
        }
    }

    private func taskFilterOption(_ target: TaskFilter, _ title: String) -> some View {
        let selected = taskFilter == target
        return Button { taskFilter = target } label: {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(selected ? .primary : .secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background {
                    if selected { Capsule().fill(Color.primary.opacity(0.12)) }
                }
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// A series is a summary note. It has no transcript switcher.
    private var viewingSeriesNote: Bool {
        if case .session(let url) = nav.item {
            return store.seriesDisplayName(of: url) != nil
        }
        return false
    }

    private var showsNoteSwitcher: Bool {
        selection != .home && selection != .templates && !viewingSeriesNote
    }

    private var showsNoteRecord: Bool {
        nav.item != .home && nav.item != .templates
    }

    @ViewBuilder private var noteRecordButton: some View {
        Group {
            if isViewingSaved {
                RecordButton(capture: capture, onStart: {
                    if case .session(let saved) = nav.item { startAppend(to: saved) }
                })
            } else {
                RecordButton(capture: capture, onStart: startCapture)
            }
        }
        .disabled(pendingRecordingStart != nil)
    }

    /// Transcript / Notes, hand-rolled rather than a segmented `Picker`: that style
    /// takes only a bare `Text` or `Image` per segment on macOS, so a `Label` arrives
    /// stripped of its icon and an `HStack` splits into two segments of its own.
    ///
    /// `doc.text` is the note glyph the Tasks list already uses, and the bubble echoes
    /// the transcript's own speech turns.
    @ViewBuilder private var paneSwitcher: some View {
        let options = HStack(spacing: 2) {
            paneOption(.transcript, "Transcript", "text.bubble")
            paneOption(.notes, "Notes", "doc.text")
        }
        .padding(.horizontal, 3)
        .padding(.vertical, 2)
        // Clear glass hides the toolbar's own pills, which suits a lone glyph but
        // leaves this pair of labels on the transcript itself. Tinted in light
        // mode has the same problem: the system pill is there and invisible.
        // A capsule of our own is the chrome in every appearance.
        if liquidGlass {
            options.glassEffect(AppAppearance.glass(), in: .capsule)
        } else {
            options
                .background(Capsule().fill(Color.primary.opacity(0.08)))
                .overlay {
                    Capsule().strokeBorder(.primary.opacity(0.14), lineWidth: 1)
                }
        }
    }

    private func paneOption(_ target: SessionPane,
                            _ title: String,
                            _ icon: String) -> some View {
        let selected = pane == target
        return Button { pane = target } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(selected ? .primary : .secondary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background {
                if selected { Capsule().fill(Color.primary.opacity(0.12)) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    /// Clear glass leaves the toolbar buttons bare, so the icons sit directly on the
    /// note's panel; Tinted keeps the system's glass pills, which need the contrast.
    private var toolbarPillVisibility: Visibility {
        liquidGlass ? .hidden : .automatic
    }

    /// Toolbar items centre themselves in the 52pt title band, which reads high now
    /// that the note's panel starts 8pt down: this drops everything sitting over the
    /// panel to the centre of the panel's top strip instead. The sidebar's own run
    /// keeps the band's centre, where it lines up with the traffic lights.
    ///
    /// Only in Clear glass, and only because the pills are hidden there. A shared
    /// background belongs to the toolbar item, not to the view inside it, so it stays
    /// where it is while the content shifts — Tinted keeps its pills, so it has to
    /// keep the band's centre with them.
    private var toolbarGlyphDrop: CGFloat {
        liquidGlass ? 4 : 0
    }

    // MARK: - Actions

    private func triggerEnhance() {
        engine.prewarm()
        enhanceTick += 1
    }

    private func startCapture() {
        nav.item = .liveCurrent
        pane = .transcript
        presentRecordingConsent(for: .newSession)
    }

    /// Records a new segment into an existing saved session. Stays on that
    /// session's view (which shows the existing transcript plus the live lines),
    /// and on Stop the new segment is appended to its file.
    private func startAppend(to url: URL) {
        pane = .transcript
        presentRecordingConsent(for: .append(url))
    }

    private func presentRecordingConsent(
        for request: PendingRecordingStart
    ) {
        withAnimation(.easeInOut(duration: 0.2)) {
            showAI = false
            pendingCandidates = []
            showAllTerms = false
            pendingRecordingStart = request
        }
        warmConsentCapture()
    }

    /// Loads the speech recognizers while the consent card is up. A calendar Join
    /// records into a new note, which has no extra languages yet.
    private func warmConsentCapture() {
        let ids: [String]
        if notchModel.joinedFromCalendar {
            ids = []
        } else if case .append(let url) = pendingRecordingStart {
            ids = store.extraLanguages(of: url)
        } else {
            ids = extraLanguageIDs
        }
        capture.warmForConsent(extraIDs: ids)
    }

    private func confirmRecordingStart(_ request: PendingRecordingStart) {
        capture.peerLocaleIDs = extraLanguageIDs
        switch request {
        case .newSession:
            // A normal live recording never appends into an existing file.
            capture.appendTarget = nil
            capture.appendBaseTranscript = nil
        case .append(let url):
            capture.appendTarget = url
            capture.appendBaseTranscript = store.rawTranscript(of: url)
            capture.peerLocaleIDs = store.extraLanguages(of: url)
        }
        // Enter the starting state before dismissing consent so compact-window
        // logic never observes an idle gap and begins shrinking.
        capture.start()
        withAnimation(.easeInOut(duration: 0.16)) {
            pendingRecordingStart = nil
        }
    }

    private func cancelRecordingStart() {
        withAnimation(.easeInOut(duration: 0.16)) {
            pendingRecordingStart = nil
        }
    }

    private func openSetup() {
        if showSetup {
            closeSetup()
            return
        }
        setupReturnSelection = selection
        // Setup pulls the compact window out to full width, so this runs on the window
        // resize's own animation rather than a shorter one of its own.
        withAnimation(WindowSizer.contentAnimation) {
            showAI = false
            nav.item = nil
            showTasks = false
            tasksReturnSelection = nil
            showSetup = true
        }
    }

    private func closeSetup() {
        let previous = setupReturnSelection
        setupReturnSelection = nil
        withAnimation(WindowSizer.contentAnimation) {
            showSetup = false
            if nav.item == nil { nav.item = previous }
        }
    }

    private func openTasks() {
        if nav.item == .tasks {
            closeTasks()
            return
        }
        tasksReturnSelection = selection
        withAnimation(WindowSizer.contentAnimation) {
            nav.item = .tasks
        }
    }

    private func closeTasks() {
        let previous = tasksReturnSelection ?? .home
        tasksReturnSelection = nil
        withAnimation(WindowSizer.contentAnimation) {
            showTasks = false
            nav.item = previous == .tasks ? .home : previous
        }
    }

    /// Jumps from the central Tasks surface to a note's Notes pane.
    private func openNoteFromTasks(_ url: URL) {
        tasksReturnSelection = nil
        withAnimation(.easeInOut(duration: 0.2)) {
            showTasks = false
            pane = .notes
            nav.item = .session(url)
        }
    }

    private func loadExtraLanguages(for item: SidebarItem? = nil) {
        switch item ?? nav.item ?? .home {
        case .session(let url):
            extraLanguageIDs = store.extraLanguages(of: url)
        case .liveCurrent:
            extraLanguageIDs = NoteLanguages.lastUsed()
        default:
            break
        }
    }

    private func commitExtraLanguages(_ ids: [String]) {
        let defaultID = MeetingLanguageSetting.locale.identifier(.bcp47)
        let cleaned = NoteLanguages.normalized(ids.filter { $0 != defaultID })
        extraLanguageIDs = cleaned
        NoteLanguages.setLastUsed(cleaned)
        switch nav.item ?? .home {
        case .session(let url):
            store.setExtraLanguages(cleaned, on: url)
        case .liveCurrent:
            if let url = store.liveURL {
                store.setExtraLanguages(cleaned, on: url)
            }
        default:
            break
        }
    }

    private func newSession() {
        showSetup = false
        setupReturnSelection = nil
        showTasks = false
        tasksReturnSelection = nil
        capture.newSession()
        nav.item = .liveCurrent
        pane = .transcript
        composingNew = true
    }

    /// Opens the meeting, writes a note for it, and asks to start transcription.
    /// Meeting Detected stays down; this Join is the start.
    private func joinCalendar(_ event: CalendarEventItem) {
        guard let link = event.join else { return }
        quietMeetingPrompt()
        NSWorkspace.shared.open(link.url)
        openEventNote(event)
    }

    /// The meeting is already open. Write the note and ask to start transcription.
    /// The calendar row keeps Take Notes.
    private func takeNotesCalendar(_ event: CalendarEventItem) {
        quietMeetingPrompt()
        openEventNote(event)
    }

    /// Puts a Meeting Detected or Meeting Starting card away so consent is asked once.
    private func quietMeetingPrompt() {
        meetings.quietNextDetection()
        if case .meeting(.detected) = notchModel.mode {
            notchModel.dismiss()
        }
        if case .meeting(.starting) = notchModel.mode {
            notchModel.dismiss()
        }
    }

    private func openEventNote(_ event: CalendarEventItem) {
        guard let url = store.createEventNote(
            title: event.title,
            start: event.start,
            people: event.participants,
            emails: event.participantEmails
        ) else { return }
        showTasks = false
        tasksReturnSelection = nil
        showSetup = false
        setupReturnSelection = nil
        pane = .transcript
        nav.item = .session(url)
        presentRecordingConsent(for: .append(url))
    }

    /// Creates the note file first, then opens it. Typing happens in the saved
    /// editor, so the first letter does not swap the page out from under the cursor.
    private func newNote() {
        showTasks = false
        tasksReturnSelection = nil
        showSetup = false
        capture.newSession()
        guard let url = store.createEmptyNote() else { return }
        blankNoteURL = url
        justPromotedURL = url
        pane = .notes
        composingNew = false
        nav.item = .session(url)
    }

    /// Notes-only flow: the moment a blank compose view has typed notes (and no
    /// recording), persist it as a real saved note and switch into it, so it
    /// appears in the sidebar and edits autosave from then on.
    private func promoteIfNeeded(_ notes: String) {
        guard (selection ?? .liveCurrent) == .liveCurrent,
              !capture.isActive,
              capture.entries.isEmpty,
              !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        guard let url = store.finishLive(title: capture.currentTitle, entries: [], notes: notes) else { return }
        pane = .notes
        justPromotedURL = url
        nav.item = .session(url)
        // Reset the live buffer so a later New (or recording) starts clean and
        // never writes back into this now-independent note.
        DispatchQueue.main.async { capture.newSession() }
    }

    /// Opens the conversation panel over the note. Home has its own field.
    private func askAI() {
        if !showAI {
            pendingCandidates = []
            showAllTerms = false
            showTemplates = false
            showNoteTasks = false
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            showAI.toggle()
        }
    }

    private func closeGlossary() {
        if showAllTerms {
            showAllTerms = false
        } else {
            pendingCandidates = []
        }
    }

    /// Opens the Templates page. `creatingNew` adds one and lands in its editor.
    private func openTemplates(creatingNew: Bool) {
        if creatingNew {
            let id = enhanceTemplates.add()
            selectedEnhanceTemplateID = id.uuidString
            editingEnhanceTemplateID = id
        } else {
            editingEnhanceTemplateID = nil
        }
        showAI = false
        showAllTerms = false
        showNoteTasks = false
        pendingCandidates = []
        showTemplates = false
        nav.item = .templates
    }

    private func closeTemplates() {
        editingEnhanceTemplateID = nil
        showTemplates = false
    }

    /// Shows or hides the open note's tasks, driven by the chip beside the enhance
    /// bar. One control for both directions: the chip is where the count lives, so
    /// it is also where you go to put the list away.
    private func toggleNoteTasks() {
        if showNoteTasks {
            showNoteTasks = false
        } else {
            showAI = false
            showTemplates = false
            showAllTerms = false
            pendingCandidates = []
            showNoteTasks = true
        }
    }

    private func closeNoteTasks() {
        showNoteTasks = false
    }
}

/// Removes the automatic sidebar-toggle toolbar item when `active` (compact).
/// Sizes the sidebar column. Expanded needs a *minimum*: a plain ideal width loses
/// to AppKit's autosaved divider position, and too narrow a column pushes the
/// sidebar's toolbar buttons into the window's overflow menu. Compact must not have
/// one — the window is only 300pt wide there, and a minimum it can't honour makes
/// AppKit squeeze the column to ~140pt, stranding a dead strip beside the list.
private enum DockedKind: Equatable {
    case tasks, templates, glossary
}

private struct SidebarColumnWidth: ViewModifier {
    let compact: Bool

    // Compact floats the sidebar over a full-width detail. A minimum alone lets the
    // panel grow across the button strip; the max keeps the rounded edge beside
    // those buttons. 200 is the resting expanded width. A docked Tasks column
    // takes its space from the note; the sidebar keeps this width.
    static let compactWidth: CGFloat = 220
    static let expandedWidth: CGFloat = 200

    private var width: CGFloat {
        compact ? Self.compactWidth : Self.expandedWidth
    }

    func body(content: Content) -> some View {
        // Both sizes go through the same modifiers. Switching between two different
        // sets of them changed the view tree mid-resize, which made AppKit rebuild the
        // split view while the window was still growing.
        content
            .frame(minWidth: width, idealWidth: width,
                   maxWidth: compact ? width : nil, alignment: .leading)
            .navigationSplitViewColumnWidth(min: width, ideal: width,
                                            max: compact ? width : 420)
    }
}

private struct RemoveSidebarToggle: ViewModifier {
    let active: Bool
    func body(content: Content) -> some View {
        if active {
            content.toolbar(removing: .sidebarToggle)
        } else {
            content
        }
    }
}

/// What's New. Shown once per version, after first-run setup is finished.
private struct HomeIntroPage: View {
    let version: String
    let onDone: () -> Void

    private static let releases = URL(string: "https://github.com/salesforce-misc/thread/releases")!

    private struct Row {
        let symbol: String
        let title: String
        let detail: String
        var heading: String? = nil
        var actionTitle: String? = nil
        var action: (() -> Void)? = nil
    }

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(title)
                                .font(.system(size: 28, weight: .bold))
                            Text(intro)
                                .font(.system(size: 13))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: max(geo.size.width * 0.8, 280), alignment: .leading)

                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                                if let heading = row.heading {
                                    Text(heading)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 14)
                                        .padding(.top, index == 0 ? 0 : 18)
                                        .padding(.bottom, 4)
                                } else if index > 0 {
                                    Rectangle()
                                        .fill(.primary.opacity(0.12))
                                        .frame(height: 1)
                                }
                                rowView(row)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)

                        Button("All releases") {
                            NSWorkspace.shared.open(Self.releases)
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    }
                    .padding(.leading, 32)
                    .padding(.trailing, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                }
                Button("Done", action: onDone)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .padding(.bottom, 20)
                    .frame(maxWidth: .infinity)
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .clippedToDetailPanel()
        .detailPanelBackground()
        .navigationTitle("")
    }

    private var title: String { "What's new" }

    private var intro: String { "Version \(version)." }

    private var rows: [Row] {
        [
                Row(symbol: "xmark",
                    title: "Remove a dictation",
                    detail: "Each saved line on Dictations has an x beside Copy. It removes that one line. Thanks to Maurizio Bella.",
                    heading: "1.0.31"),
                Row(symbol: "waveform",
                    title: "System audio",
                    detail: "Settings → Context → Speech Dictation. It starts on. A dictation also hears the computer, and the bubble shows those words with yours. Your microphone leads the pasted line. A loud computer keeps the other voice with it, and the speakers stay out of your line. Dictation still waits while a meeting is being transcribed. This needs Screen Recording. Without it, dictation uses the microphone alone. Thanks to Maurizio Bella.",
                    heading: "Previous · 1.0.30"),
                Row(symbol: "person.wave.2",
                    title: "Speaker identification",
                    detail: "On that same page, under System audio, and only while System audio is on. It starts on. It names the other voice from the lit tile in the meeting window, using the rate under Meeting Transcription."),
                Row(symbol: "arrow.triangle.2.circlepath",
                    title: "Slack full backup",
                    detail: "Settings → Integration → Slack full backup. It starts off, so recording, summaries, and the notes on this Mac stay as they are. The circle beside New Note shows up only after that switch is on, and only while Slack is connected. Daily and weekly run at 10:00am, or the next time Thread opens. A note that already matches its canvas is left alone. Edits you make in Slack stay in Slack.",
                    heading: "Previous · 1.0.29"),
                Row(symbol: "doc.on.doc",
                    title: "Slackbot skill",
                    detail: "On that same page, under Slack full backup. Copy gives you a skill for a Slackbot that searches canvases whose titles start with Thread:. Thread does not run that search, and nothing is sent until Enable Integration is on."),
                Row(symbol: "calendar",
                    title: "Canvas",
                    detail: "If Auto-create canvas is already on, the next time a recording stops, that note’s canvas uses the current shape. The title is Thread, the series name, and the day. The body has the day, the attendees, and the series link. The note in Thread keeps its own name."),
                Row(symbol: "airpods.gen3",
                    title: "Headset",
                    detail: "Dictation uses the microphone macOS has selected, including a Bluetooth headset. Turning that headset off or on closes the shelf and leaves Thread running. The next press uses the mic that is connected. Thanks to Maurizio Bella.",
                    heading: "Previous · 1.0.28"),
                Row(symbol: "character.bubble",
                    title: "More than one language",
                    detail: "Settings → Context → Language. Catinat Multi-Language Processing is off, and marked Experimental. When it is on, a call that uses more than one language keeps one recognizer’s sentence and drops the other. It does not mix the two. Thanks to Alexandre Catinat.",
                    heading: "Previous · 1.0.27"),
                Row(symbol: "textformat.size",
                    title: "Transcript size",
                    detail: "Settings → Appearance, under Theme. The live transcript can be 13, 16, 19, or 22. Speaker names stay smaller. Thanks to Maurizio Bella."),
                Row(symbol: "mic",
                    title: "Dictations",
                    detail: "Finished shortcut lines are kept in the sidebar, newest first, with Copy on each one. Settings → Context → Speech Dictation → Lines to keep starts at 5, and can be 10 or 50. Zero keeps nothing and hides Dictations. The shortcut still pastes. Thanks to Maurizio Bella."),
                Row(symbol: "keyboard",
                    title: "Notes",
                    detail: "Typing in a note stays responsive. The note is saved after a pause, or when you leave it.",
                    heading: "Previous · 1.0.25"),
                Row(symbol: "textformat",
                    title: "Format",
                    detail: "Select text and a bar appears for Text, headings, bold, italic, strikethrough, link, and lists. It closes when you click away."),
                Row(symbol: "rectangle.compress.vertical",
                    title: "Series",
                    detail: "Click a series to fold its dates. Click it again to open the summary."),
                Row(symbol: "folder",
                    title: "Folders",
                    detail: "A folder inside My Notes shows as its own name."),
                Row(symbol: "phone.down",
                    title: "Leaving a call",
                    detail: "Leaving a Meet, Teams, or Zoom call in Chrome can end the recording even if the tab stays open. Stop still works. Mute still follows the mute button that is on screen."),
                Row(symbol: "sparkles",
                    title: "Setup",
                    detail: "The first time Thread opens, it asks for access, how alerts look, the language, and dictation. Calendar connects to Apple Calendar. Slack stays optional.",
                    heading: "Previous · 1.0.24"),
                Row(symbol: "arrow.right.circle",
                    title: "Install",
                    detail: "The download window shows where to drag Thread into Applications."),
                Row(symbol: "person.wave.2",
                    title: "Teams in the browser",
                    detail: "The person whose tile lights up is named on the transcript. Chrome, Edge, Brave, and Arc. The Teams app is unchanged.",
                    heading: "Previous · 1.0.23"),
                Row(symbol: "app.badge",
                    title: "Badge",
                    detail: "Meeting Starting, Meeting Detected, and Meeting ended use a badge at the top right of the main display. This is the default. The notch is still in Settings → Appearance → Notification.",
                    heading: "Previous · 1.0.22"),
                Row(symbol: "bell",
                    title: "The alert",
                    detail: "One line: the meeting icon, the title, the action, and a close button. Join and Take notes open the consent card. I’ve notified everyone — Start begins the transcription. End & summarize stops the recording and writes the summary."),
                Row(symbol: "square.and.pencil",
                    title: "Take Notes",
                    detail: "Each calendar row on Home has Take Notes next to Join. It opens that event’s note and the consent panel. It does not open the meeting link."),
                Row(symbol: "text.bubble",
                    title: "Transcript",
                    detail: "Settings → Appearance. Finished lines only hides the line while it is still being written. New line on each pause gives the same person a new bubble when they pause. A different person still starts a new line."),
                Row(symbol: "waveform",
                    title: "Starting",
                    detail: "The speech recognizers load while the consent card is up, so Start is less likely to stall the Mac."),
                Row(symbol: "heart",
                    title: "Thanks",
                    detail: "Thanks to Reilly Hawkins for their feedback and suggestions for these items."),
                Row(symbol: "building.2",
                    title: "Room names",
                    detail: "A room name can include numbers on Meet, Zoom, and Teams. Boston (19, C11) and Studio 5 stay. A name that is only digits does not.",
                    heading: "Previous · 1.0.21"),
                Row(symbol: "translate",
                    title: "Languages",
                    detail: "The button next to Transcribe is the translate icon. It still picks up to three extra languages for the note."),
                Row(symbol: "video",
                    title: "Meeting Detected",
                    detail: "A new Meet, Teams, or Zoom room shows Meeting Detected even when another meeting is already on the calendar. The card stays up while Thread is the front window."),
                Row(symbol: "checkmark.shield",
                    title: "Join",
                    detail: "Join on Meeting Starting opens the consent card. I’ve notified everyone — Start is what begins the transcription."),
                Row(symbol: "waveform",
                    title: "Speakers",
                    detail: "When the microphone is only the other person’s audio from the speakers, that stretch is not saved as you. Meet, Teams, and Zoom."),
                Row(symbol: "mic.slash",
                    title: "Muted",
                    detail: "While you are muted, other people playing through your speakers no longer show up as you. Meet, Teams, and Zoom.",
                    heading: "Previous · 1.0.20"),
                Row(symbol: "mic.slash",
                    title: "Mute tracking",
                    detail: "Leaving a Meet or Teams tab in Chrome keeps the last mute or unmute. Closing the tab, or leaving the call, is what ends it.",
                    heading: "Previous · 1.0.19"),
                Row(symbol: "video",
                    title: "Teams in Chrome",
                    detail: "Meeting End Detected no longer appears just because you switched tabs."),
                Row(symbol: "bubble.left.and.bubble.right",
                    title: "Slack",
                    detail: "Go to Settings → Integration. Disconnect Slack, then connect it again. Thread can then refresh the login in the background when it expires.",
                    heading: "Previous · 1.0.18"),
                Row(symbol: "character.bubble",
                    title: "Summary language",
                    detail: "The summary follows Default Language in Settings → Context, including the headings."),
                Row(symbol: "moon",
                    title: "Dark note",
                    detail: "The top of the note uses the same glass as the rest of the card. The line under the title is gone."),
                Row(symbol: "sidebar.left",
                    title: "Sidebar",
                    detail: "The list is narrower, so the note has more room."),
                Row(symbol: "globe",
                    title: "More languages",
                    detail: "Up to three more languages on a note, from the globe next to Transcribe. The live line shows Listening, then Translating, then the sentence. Audio playing through the Mac is kept once. Thanks to Martijn Veldkamp, github.com/salesforce-misc/thread/issues/2.",
                    heading: "Previous · 1.0.16"),
                Row(symbol: "character.bubble",
                    title: "Default Language",
                    detail: "Settings → Context, marked Beta. Meetings and dictation use it. System follows your Mac. Glossary and filler words stay off when this is not English."),
                Row(symbol: "rectangle.tophalf.filled",
                    title: "Notch",
                    detail: "Not Now removes the notch. Meeting Starting uses the full card, so the event title is not cut off."),
                Row(symbol: "calendar",
                    title: "Calendar",
                    detail: "Home shows Connect when Calendar is off. Settings → Integration → Calendar can Authenticate or Disconnect."),
                Row(symbol: "text.alignleft",
                    title: "The note",
                    detail: "Text scrolling under Transcript / Notes fades out. The note sits closer to the left."),
                Row(symbol: "mic.slash",
                    title: "Mute",
                    detail: "After Thread has seen the meeting, mute and unmute keep working while you are looking at the note.",
                    heading: "Previous · 1.0.17"),
                Row(symbol: "rectangle.tophalf.filled",
                    title: "Meeting Detected",
                    detail: "The card hides while the note is in front and comes back when you return to the meeting. Looking at the note no longer skips that Meet.")
        ]
    }

    private func rowView(_ row: Row) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: row.symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20)
            VStack(alignment: .leading, spacing: 3) {
                Text(row.title)
                    .font(.system(size: 13, weight: .semibold))
                Text(row.detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actionTitle = row.actionTitle, let action = row.action {
                    Button(actionTitle, action: action)
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.top, 2)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }
}

/// Soft frost where Home scrolls under the window edge or the ask field.
private struct HomeEdgeFade: View {
    var edge: Edge

    var body: some View {
        VisualEffectView(material: .fullScreenUI, blendingMode: .withinWindow)
            .mask {
                LinearGradient(gradient: Gradient(stops: stops), startPoint: .top, endPoint: .bottom)
            }
            .allowsHitTesting(false)
    }

    private var stops: [Gradient.Stop] {
        if edge == .top {
            return [
                .init(color: .black, location: 0),
                .init(color: .black.opacity(0.55), location: 0.28),
                .init(color: .black.opacity(0.18), location: 0.62),
                .init(color: .clear, location: 1)
            ]
        }
        return [
            .init(color: .clear, location: 0),
            .init(color: .black.opacity(0.12), location: 0.28),
            .init(color: .black.opacity(0.4), location: 0.55),
            .init(color: .black, location: 0.82),
            .init(color: .black, location: 1)
        ]
    }
}

/// Turns a JSON series reply into paragraphs. Plain prose is left as it is.
enum SeriesSummaryText {
    /// One sentence from a meeting's Overview, skipping the heading itself.
    static func sentence(from notes: String) -> String {
        firstSentence(overviewBody(notes))
    }

    static func looksLikeJSON(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") { return true }
        let lower = trimmed.lowercased()
        return lower.contains("```json")
            || lower.contains("\"series_purpose\"")
            || lower.contains("\"open_questions\"")
    }

    static func prose(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let object = jsonObject(in: trimmed) {
            let joined = paragraphs(from: object)
            if !joined.isEmpty { return joined }
        }
        let stripped = stripFormatNoise(stripFences(trimmed))
        if looksLikeJSON(stripped) { return "" }
        return stripped
    }

    private static func paragraphs(from object: [String: Any]) -> String {
        var parts: [String] = []
        for key in ["series_purpose", "purpose", "summary", "decisions", "changes"] {
            if let text = plain(object[key]), !text.isEmpty { parts.append(text) }
        }
        if let questions = plain(object["open_questions"]), !questions.isEmpty {
            let lines = questions
                .components(separatedBy: "\n")
                .map { $0.hasPrefix("- ") ? $0 : "- \($0)" }
            parts.append(lines.joined(separator: "\n"))
        }
        return parts.joined(separator: "\n\n")
    }

    private static func plain(_ value: Any?) -> String? {
        if let text = value as? String {
            let clean = stripFormatNoise(text)
            return clean.isEmpty ? nil : clean
        }
        if let list = value as? [String] {
            let lines = list.compactMap { item -> String? in
                let clean = stripFormatNoise(item)
                return clean.isEmpty ? nil : clean
            }
            return lines.isEmpty ? nil : lines.joined(separator: "\n")
        }
        return nil
    }

    private static func jsonObject(in text: String) -> [String: Any]? {
        for candidate in [text, stripFences(text)] {
            if let object = decodeObject(candidate) { return object }
            guard let start = candidate.firstIndex(of: "{"),
                  let end = candidate.lastIndex(of: "}"),
                  start < end,
                  let object = decodeObject(String(candidate[start...end])) else { continue }
            return object
        }
        return nil
    }

    private static func decodeObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private static func stripFences(_ text: String) -> String {
        var lines = text.components(separatedBy: .newlines)
        lines.removeAll { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("```")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func overviewBody(_ notes: String) -> String {
        var lines: [String] = []
        var inOverview = false
        var sawOverview = false
        for raw in notes.components(separatedBy: .newlines) {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("#") {
                let title = trimmed.drop(while: { $0 == "#" || $0.isWhitespace }).lowercased()
                if title == "overview" {
                    inOverview = true
                    sawOverview = true
                    continue
                }
                if inOverview { break }
                continue
            }
            if trimmed.isEmpty {
                if inOverview && !lines.isEmpty { break }
                continue
            }
            var text = trimmed
            while text.hasPrefix("- ") || text.hasPrefix("* ") || text.hasPrefix("• ") {
                text = String(text.dropFirst(2)).trimmingCharacters(in: .whitespaces)
            }
            guard !text.isEmpty else { continue }
            if inOverview {
                lines.append(text)
            } else if !sawOverview {
                lines.append(text)
                break
            }
        }
        return lines.joined(separator: " ")
    }

    private static func firstSentence(_ text: String) -> String {
        var rest = text.trimmingCharacters(in: .whitespacesAndNewlines)
        while !rest.isEmpty {
            guard let idx = rest.firstIndex(where: { ".!?".contains($0) }) else {
                return rest.count <= 200 ? rest : String(rest.prefix(200)).trimmingCharacters(in: .whitespaces) + "…"
            }
            let sentence = String(rest[...idx]).trimmingCharacters(in: .whitespaces)
            let next = rest.index(after: idx)
            if sentence.count >= 24 || next == rest.endIndex { return sentence }
            let remainder = String(rest[next...]).trimmingCharacters(in: .whitespaces)
            if remainder.isEmpty { return sentence }
            rest = remainder
        }
        return ""
    }

    private static func stripFormatNoise(_ text: String) -> String {
        text.components(separatedBy: .newlines)
            .filter { line in
                let lower = line.lowercased()
                return !lower.contains("json format") && !lower.contains("respond using the following")
            }
            .joined(separator: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Debounces a model rewrite of a series note after the meetings under it change.
@MainActor
final class SeriesSummaryCoordinator {
    static let shared = SeriesSummaryCoordinator()
    private var tasks: [String: Task<Void, Never>] = [:]
    private var hashes: [String: Int] = [:]

    func schedule(_ request: SeriesSummaryRequest, engine: AskEngine, store: SessionStore) {
        let key = request.url.path
        tasks[key]?.cancel()
        let members = request.members
        let url = request.url
        tasks[key] = Task {
            try? await Task.sleep(nanoseconds: 700_000_000)
            guard !Task.isCancelled else { return }
            let prompt = store.seriesModelPrompt(members: members)
            let hash = prompt.hashValue
            let existing = store.loadNotes(url).trimmingCharacters(in: .whitespacesAndNewlines)
            if !SeriesSummaryText.looksLikeJSON(existing), self.hashes[key] == hash { return }
            guard let summary = await engine.summarizeSeries(prompt), !Task.isCancelled else { return }
            let prose = SeriesSummaryText.prose(summary)
            guard !prose.isEmpty, !SeriesSummaryText.looksLikeJSON(prose) else { return }
            self.hashes[key] = hash
            store.setSeriesSummary(prose, on: url)
        }
    }
}

/// Every note in a series, dragged together onto a folder.
struct SeriesDrag: Codable, Transferable {
    var paths: [String]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .json)
    }
}

/// One event on Home. The title opens the people and the description.
private struct HomeCalendarEventRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let event: CalendarEventItem
    let expanded: Bool
    let toggle: () -> Void
    var onJoin: () -> Void = {}
    var onTakeNotes: () -> Void = {}

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                Button(action: toggle) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(event.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(event.isNow ? "Now · \(event.schedule)" : event.schedule)
                            .font(.system(size: 12))
                            .foregroundStyle(event.isNow ? Color(nsColor: .systemBlue) : Color.secondary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(expanded ? "Hide \(event.title)" : "Show \(event.title)")
                if let join = event.join {
                    HStack(spacing: 14) {
                        Button(action: onTakeNotes) {
                            HStack(spacing: 5) {
                                Image(systemName: "square.and.pencil")
                                    .font(.system(size: 12, weight: .medium))
                                Text("Take Notes")
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Take Notes")
                        Button(action: onJoin) {
                            HStack(spacing: 5) {
                                Image(join.icon)
                                    .resizable()
                                    .interpolation(.high)
                                    .scaledToFit()
                                    .frame(width: 14, height: 14)
                                Text("Join")
                                    .font(.system(size: 13, weight: .medium))
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Join")
                    }
                    .foregroundStyle(colorScheme == .dark ? Color(white: 0.72) : Color(white: 0.28))
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if !event.participants.isEmpty {
                        CalendarChipFlow(spacing: 6) {
                            ForEach(event.participants, id: \.self) { name in
                                Text(name)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                            }
                        }
                    }
                    if !event.notes.characters.isEmpty {
                        Text(event.notes)
                            .textSelection(.enabled)
                            .tint(.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }
        }
    }

}

/// Name pills that wrap, leaving the Join pill on the right.
private struct CalendarChipFlow: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? 400
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width {
                x = 0
                y += rowHeight + spacing
                rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: width, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// One recent meeting on Home.
private struct HomeMeeting: Identifiable, Equatable, Sendable {
    let url: URL
    let title: String
    let when: Date
    let line: String
    var id: URL { url }
}

/// Pulls a meeting time and the first sentence of a note for the Home list.
private enum HomeCopy {
    static func firstSentence(in markdown: String) -> String {
        for raw in markdown.components(separatedBy: .newlines) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix("<!--") { continue }
            if let range = line.range(of: #"^[-*]\s+"#, options: .regularExpression) {
                line.removeSubrange(range)
            }
            line = line.replacingOccurrences(of: "*", with: "")
                .trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            if let end = line.firstIndex(where: { ".!?".contains($0) }) {
                return String(line[...end])
            }
            if line.count > 160 { return String(line.prefix(160)) + "…" }
            return line
        }
        return ""
    }

    static func meetingDate(in text: String, title: String) -> Date? {
        SessionStore.meetingDate(in: text, title: title)
    }
}

// MARK: - Templates

/// Templates, in the same page shape as Home. A row opens its editor here.
private struct TemplatesLibrary: View {
    @ObservedObject var templates: EnhanceTemplateStore
    @Binding var selectedID: String
    @Binding var editingID: UUID?
    @FocusState private var nameFocused: Bool

    private var ordered: [EnhanceTemplate] {
        templates.templates.sorted { lhs, rhs in
            displayName(lhs).localizedCaseInsensitiveCompare(displayName(rhs)) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            GeometryReader { geo in
                ScrollView {
                    list()
                        .padding(.horizontal, 24)
                        .padding(.top, 16)
                        .padding(.bottom, 24)
                        .frame(width: geo.size.width, alignment: .leading)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
            .navigationTitle("Templates")
            .toolbar(removing: .title)
            .navigationDestination(item: $editingID) { id in
                editorPage(id)
                    .navigationTitle("Templates")
                    .toolbar(removing: .title)
            }
        }
        .clippedToDetailPanel()
        .detailPanelBackground()
    }

    /// The system back button returns here. The title is what that button says.
    /// A pushed page does not keep the list's panel, so this one draws its own.
    private func editorPage(_ id: UUID) -> some View {
        ScrollView {
            if let template = binding(for: id) {
                editor(template)
                    .padding(.leading, 32)
                    .padding(.trailing, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .clippedToDetailPanel()
        .detailPanelBackground()
        .navigationBarBackButtonHidden(true)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    editingID = nil
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 13, weight: .semibold))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to Templates")
                .help("Back to Templates")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    private func binding(for id: UUID) -> Binding<EnhanceTemplate>? {
        guard let index = templates.templates.firstIndex(where: { $0.id == id }) else { return nil }
        return Binding(
            get: { templates.templates[index] },
            set: { templates.templates[index] = $0 }
        )
    }

    private func list() -> some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Templates")
                    .font(.system(size: 22, weight: .bold))
                Text("Notes use the template marked Default, unless a note has chosen its own.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(ordered.enumerated()), id: \.element.id) { index, template in
                    if index > 0 {
                        Rectangle()
                            .fill(.primary.opacity(0.12))
                            .frame(height: 1)
                    }
                    templateRow(title: displayName(template),
                                subtitle: template.instructions.isEmpty
                                    ? "No custom instructions"
                                    : template.instructions,
                                inUse: isInUse(template)) {
                        editingID = template.id
                    }
                }
                Rectangle()
                    .fill(.primary.opacity(0.12))
                    .frame(height: 1)
                Button(action: addTemplate) {
                    HStack(spacing: 8) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                        Text("New Template")
                            .font(.system(size: 13, weight: .semibold))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New Template")
            }
        }
    }

    private func templateRow(title: String,
                             subtitle: String,
                             inUse: Bool,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    if inUse {
                        Text("Default")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                    }
                }
                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(inUse ? "\(title), default" : title)
    }

    private func isInUse(_ template: EnhanceTemplate) -> Bool {
        if selectedID == template.id.uuidString { return true }
        return selectedID.isEmpty && template.id == templates.overviewID
    }

    private func editor(_ template: Binding<EnhanceTemplate>) -> some View {
        let id = template.wrappedValue.id
        let isDefault = selectedID == id.uuidString
            || (selectedID.isEmpty && id == templates.overviewID)
        return VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Untitled Template", text: template.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 28, weight: .bold))
                    .focused($nameFocused)
                Text(isDefault
                     ? "Default for every note that has not chosen its own."
                     : "Added to Thread's grounding and formatting rules.")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }

            TextEditor(text: template.instructions)
                .font(.system(size: 13))
                .scrollContentBackground(.hidden)
                .frame(minHeight: 220)
                .accessibilityLabel("Template instructions")

            HStack(spacing: 16) {
                if !isDefault {
                    Button("Use as default") { selectedID = id.uuidString }
                        .buttonStyle(.plain)
                        .font(.system(size: 13, weight: .semibold))
                }
                Button("Delete Template", role: .destructive) {
                    delete(template.wrappedValue)
                }
                .buttonStyle(.plain)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            if template.wrappedValue.name.isEmpty { nameFocused = true }
        }
    }

    private func displayName(_ template: EnhanceTemplate) -> String {
        let name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled Template" : name
    }

    private func addTemplate() {
        let id = templates.add()
        selectedID = id.uuidString
        editingID = id
    }

    private func delete(_ template: EnhanceTemplate) {
        if selectedID == template.id.uuidString { selectedID = "" }
        editingID = nil
        DispatchQueue.main.async { templates.remove(template) }
    }
}

// MARK: - Sidebar

enum SidebarItem: Hashable {
    case home
    case tasks
    case dictation
    case templates
    case liveCurrent
    case session(URL)
}

/// Which row is open. Views that draw the page observe this. The window does
/// not, so a click between notes does not rebuild the sidebar or the toolbar.
@MainActor
final class NoteNavigation: ObservableObject {
    @Published var item: SidebarItem? = .home

    enum Kind: Equatable {
        case home, tasks, dictation, templates, live, session
    }

    static func kind(of item: SidebarItem?) -> Kind {
        switch item ?? .home {
        case .home: return .home
        case .tasks: return .tasks
        case .dictation: return .dictation
        case .templates: return .templates
        case .liveCurrent: return .live
        case .session: return .session
        }
    }
}

/// Draws the page for the open row. Observing the row here, and not on the
/// window, is what keeps a click from rebuilding everything around the page.
private struct NoteDetailHost<Content: View>: View {
    @ObservedObject var nav: NoteNavigation
    @ViewBuilder var content: (SidebarItem?) -> Content

    var body: some View {
        content(nav.item)
    }
}

/// Forwards row changes without making the window observe them.
private struct NoteSelectionRelay: View {
    @ObservedObject var nav: NoteNavigation
    let onChange: (SidebarItem?, SidebarItem?) -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: nav.item) { old, new in
                onChange(old, new)
            }
    }
}

/// The central Tasks surface filter: all tasks, or only open (incomplete) ones.
enum TaskFilter: String {
    case all
    case open
}

/// Move targets. A folder inside My Notes is shown as its own name, not "My Notes / …".
@MainActor
private func folderChoices(in store: SessionStore, skipping parent: URL?) -> [(url: URL, title: String)] {
    var result: [(url: URL, title: String)] = []
    func walk(_ node: LibraryNode, title: String, inboxRoot: Bool) {
        if parent == nil || !store.sameFolder(node.url, parent!) {
            result.append((node.url, title))
        }
        for child in node.folders {
            let next = inboxRoot ? child.name : "\(title) / \(child.name)"
            walk(child, title: next, inboxRoot: false)
        }
    }
    for group in store.groups {
        if store.isInbox(group.folderURL) {
            walk(group.node, title: "My Notes", inboxRoot: true)
        } else {
            walk(group.node, title: group.name, inboxRoot: false)
        }
    }
    return result
}

/// The same system popover as the language picker. It does not take the click on the circle.
private struct HoverSystemPopover<Content: View>: NSViewRepresentable {
    var shown: Bool
    var content: Content

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        NSView(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.sync(shown: shown, anchor: nsView, content: content)
    }

    final class Coordinator {
        private let popover = NSPopover()
        private let host = NSHostingController(rootView: AnyView(EmptyView()))

        init() {
            popover.behavior = .applicationDefined
            popover.animates = true
            popover.contentViewController = host
        }

        func sync<V: View>(shown: Bool, anchor: NSView, content: V) {
            host.rootView = AnyView(content)
            let fitted = host.sizeThatFits(in: CGSize(width: 260, height: 800))
            let size = CGSize(width: min(max(fitted.width, 180), 260), height: max(fitted.height, 36))
            host.preferredContentSize = size
            popover.contentSize = size
            guard shown, anchor.window != nil else {
                if popover.isShown { popover.performClose(nil) }
                return
            }
            if !popover.isShown {
                popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .maxY)
            }
        }
    }
}

/// Slack mark beside New Note. A click backs up every note. The ring turns while that pass runs.
private struct SlackBackupCircle: View {
    var fill: Color
    var runningFill: Color

    @ObservedObject private var backup = SlackBackupController.shared
    @State private var hovering = false

    var body: some View {
        Button {
            backup.toggle()
        } label: {
            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !backup.running)) { context in
                let turn = backup.running
                    ? context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1) * 360
                    : 0
                ZStack {
                    Circle().fill(backup.running ? runningFill : fill)
                    Image("Slack")
                        .resizable()
                        .interpolation(.high)
                        .scaledToFit()
                        .frame(width: 13, height: 13)
                    if backup.running {
                        Circle()
                            .trim(from: 0, to: 0.72)
                            .stroke(Color.primary.opacity(0.72), style: StrokeStyle(lineWidth: 1.5, lineCap: .round))
                            .rotationEffect(.degrees(turn))
                            .padding(1)
                    }
                }
                .frame(width: 28, height: 28)
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(backup.running ? "Stop Slack canvas sync" : "Slack canvas sync")
        .onHover { hovering = $0 }
        .background {
            HoverSystemPopover(shown: hovering, content: popoverBody)
        }
    }

    private var popoverBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Slack canvas sync")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary)
            if backup.running {
                Text("Backing up \(backup.index) of \(backup.total)")
                Text(backup.currentTitle.isEmpty ? "Notes" : backup.currentTitle)
                Text("Click to stop")
            } else {
                Text("Every note with a summary or a transcript.")
            }
            if !backup.lastSyncSentence.isEmpty {
                Text(backup.lastSyncSentence)
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .frame(width: 220, alignment: .leading)
        .padding(12)
    }
}

private struct Sidebar: View {
    @ObservedObject var store: SessionStore
    @ObservedObject var search: SearchController
    @ObservedObject var notesSync: NotesSyncController
    @ObservedObject var nav: NoteNavigation
    let notesSyncEnabled: Bool
    let notesSyncAccount: String
    let isRecording: Bool
    /// A new recording, not one appending into a note already in the list.
    let isNewRecording: Bool
    /// The file being written, once it exists. Nil until the first words are saved.
    let recordingURL: URL?
    let recordingTitle: String
    var onNoteMoved: (URL, URL) -> Void = { _, _ in }
    var onNoteDeleted: (URL) -> Void = { _ in }
    var onNewNote: () -> Void = {}
    var onOpenSeries: (URL) -> Void = { _ in }

    @State private var editingURL: URL?
    @State private var editText = ""
    @FocusState private var editingFocused: Bool
    @FocusState private var searchFocused: Bool
    @Environment(\.colorScheme) private var colorScheme

    /// Persisted set of collapsed folder paths (survives launches).
    @AppStorage("thread.collapsedFolders") private var collapsedStore = ""
    /// Sub-folders start closed. A path here is one the user opened.
    @AppStorage("thread.expandedSubfolders") private var expandedStore = ""
    @AppStorage("thread.collapsedSeries") private var collapsedSeriesStore = ""
    @AppStorage(AppSettings.dictationKeepKey) private var dictationKeep = 5
    @State private var editingFolderURL: URL?
    @State private var folderEditText = ""
    @State private var dropTarget: URL?
    private var collapsedFolders: Set<String> {
        Set(collapsedStore.split(separator: "\n").map(String.init))
    }
    private func isCollapsed(_ group: SessionGroup) -> Bool {
        collapsedFolders.contains(group.folderURL.path)
    }
    private func setCollapsed(_ group: SessionGroup, _ collapsed: Bool) {
        setCollapsedKey(group.folderURL.path, collapsed)
    }

    private static let myNotesKey = "my-notes"
    private var myNotesCollapsed: Bool { collapsedFolders.contains(Self.myNotesKey) }
    private func setMyNotesCollapsed(_ collapsed: Bool) {
        setCollapsedKey(Self.myNotesKey, collapsed)
    }
    private func setCollapsedKey(_ key: String, _ collapsed: Bool) {
        var set = collapsedFolders
        if collapsed { set.insert(key) } else { set.remove(key) }
        collapsedStore = set.sorted().joined(separator: "\n")
    }
    var body: some View {
        VStack(spacing: 0) {
            searchField
            list
                .mask {
                    VStack(spacing: 0) {
                        Color.black
                        LinearGradient(colors: [.black, .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 72)
                    }
                }
        }
        .onAppear { SlackBackupController.shared.bind(store) }
        .overlay(alignment: .bottom) {
            HStack(spacing: 8) {
                Button(action: onNewNote) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.and.pencil")
                            .font(.system(size: 12, weight: .medium))
                        Text("New Note")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .background(newNoteFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .help("New Note")
                if slackBackupVisible {
                    SlackBackupCircle(fill: newNoteFill, runningFill: backupRunningFill)
                }
            }
            .padding(.horizontal, 10)
            .padding(.bottom, 10)
        }
    }

    @AppStorage(SlackMCP.fullBackupKey) private var slackFullBackup = false
    @ObservedObject private var slackAuth = SlackMCPController.shared

    /// The circle sits beside New Note only while a full backup can run.
    private var slackBackupVisible: Bool {
        slackFullBackup && slackAuth.connectedLabel != nil
    }

    private var backupRunningFill: Color {
        colorScheme == .dark ? Color(white: 0.46) : Color(white: 0.97)
    }

    /// Solid pill. The list fades out behind it instead of a bar.
    private var newNoteFill: Color {
        colorScheme == .dark ? Color(white: 0.30) : Color(white: 0.90)
    }

    /// Search stays open at the top of the sidebar. ⌘F focuses it.
    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("Search", text: $search.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($searchFocused)
            if !search.query.isEmpty {
                Button {
                    search.query = ""
                    searchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .padding(.horizontal, 10)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .onChange(of: search.focusToken) { _, _ in searchFocused = true }
    }

    /// Search is filtering the notes under the section header.
    private var isSearching: Bool { !search.query.isEmpty }

    /// Home, Tasks, Glossary, and Templates stay put. My Notes is the default
    /// place, and folders the user added sit below it.
    private var list: some View {
        List(selection: $nav.item) {
            sidebarLink("Home", systemImage: "house", item: .home)
            sidebarLink("Tasks", systemImage: "checklist", item: .tasks)
            if showsDictations {
                sidebarLink("Dictations", systemImage: "mic", item: .dictation)
            }
            sidebarLink("Templates", systemImage: "list.bullet.rectangle", item: .templates)
            notesRows
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .onChange(of: dictationKeep) { _, value in
            let count = DictationHistory.steps.contains(value) ? value : 5
            if count == 0, nav.item == .dictation {
                nav.item = .home
            }
        }
    }

    /// Zero lines means dictation is not kept, so the row stays out of the list.
    private var showsDictations: Bool {
        let count = DictationHistory.steps.contains(dictationKeep) ? dictationKeep : 5
        return count > 0
    }

    /// Plain image plus title. `Label` draws its symbol in the sidebar icon
    /// well, which disappears against this column and clips the selected row.
    private func sidebarLink(_ title: String, systemImage: String, item: SidebarItem) -> some View {
        HStack(spacing: 6) {
            Image(systemName: systemImage)
                .imageScale(.small)
                .frame(width: 16)
            Text(title)
        }
        .tag(item)
        .listRowSeparator(.hidden)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(title)
    }

    @ViewBuilder private var notesRows: some View {
        if isSearching {
            if search.results.isEmpty {
                Text("No results")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(search.results) { result in
                    SearchResultRow(result: result)
                        .tag(SidebarItem.session(result.url))
                }
            }
        } else if store.groups.isEmpty {
            emptyState
        } else {
            myNotesLabel
            if !myNotesCollapsed, let loose = store.groups.first(where: { store.isInbox($0.folderURL) }) {
                if isRecording && isNewRecording {
                    liveRecordingRow
                        .padding(.leading, indent(0))
                }
                nodeContents(loose.node, depth: 0)
            }
            ForEach(store.groups.filter { !store.isInbox($0.folderURL) }) { group in
                folderHeader(group.node, depth: 0, libraryRoot: true)
                if !isCollapsed(group) {
                    nodeContents(group.node, depth: 0)
                }
            }
            .onMove { from, to in store.moveFolders(from: from, to: to) }
        }
    }

    /// The default place. A left click opens and closes its notes. Add Folder
    /// stays its own button.
    private var myNotesLabel: some View {
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "note.text")
                    .foregroundStyle(.secondary)
                    .imageScale(.small)
                Text("My Notes")
                Spacer(minLength: 8)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.15)) {
                    setMyNotesCollapsed(!myNotesCollapsed)
                }
            }
            Button(action: { _ = store.addFolder() }) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Add Folder")
        }
        .padding(.top, 16)
        .padding(.trailing, 6)
        .listRowSeparator(.hidden)
        .contextMenu {
            if let inbox = store.inboxURL {
                Button("New Folder") { createFolder(in: inbox) }
                Button("Reveal in Finder") { store.reveal(inbox) }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard let inbox = store.inboxURL else { return false }
            return drop(urls, into: inbox)
        }
        .dropDestination(for: SeriesDrag.self) { items, _ in
            guard let inbox = store.inboxURL else { return false }
            return drop(items.flatMap { $0.paths.map { URL(fileURLWithPath: $0) } }, into: inbox)
        } isTargeted: { targeted in
            guard let inbox = store.inboxURL else { return }
            dropTarget = targeted ? inbox : (dropTarget == inbox ? nil : dropTarget)
        }
        .background(dropTarget == store.inboxURL ? Color.accentColor.opacity(0.15) : Color.clear)
    }

    /// Notes and sub-folders directly inside `node`. `depth` is how many
    /// directories sit between this content and its library folder.
    @ViewBuilder private func nodeContents(_ node: LibraryNode, depth: Int) -> some View {
        ForEach(sidebarRows(node.files, in: node.url)) { item in
            switch item.kind {
            case .file(let file):
                if !(isNewRecording && file.url == recordingURL) {
                    row(file)
                        .tag(SidebarItem.session(file.url))
                        .padding(.leading, indent(depth))
                }
            case .series(let title, let files):
                seriesHeader(title, files: files, depth: depth, folder: node.url)
                if !isSeriesCollapsed(title, in: node.url) {
                    ForEach(files) { file in
                        row(file, title: seriesDate(file))
                            .tag(SidebarItem.session(file.url))
                            .padding(.leading, indent(depth + 1))
                    }
                }
            }
        }
        ForEach(node.folders) { child in
            folderHeader(child, depth: depth, libraryRoot: false)
            if isSubfolderOpen(child.url) {
                AnyView(nodeContents(child, depth: depth + 1))
            }
        }
    }

    /// A library folder lines up with the My Notes icon. Each folder inside it steps in.
    private func indent(_ depth: Int) -> CGFloat { CGFloat(depth) * 16 }

    private var expandedSubfolders: Set<String> {
        Set(expandedStore.split(separator: "\n").map(String.init))
    }

    private func isSubfolderOpen(_ url: URL) -> Bool {
        expandedSubfolders.contains(url.path)
    }

    private func setSubfolderOpen(_ url: URL, _ open: Bool) {
        var set = expandedSubfolders
        if open { set.insert(url.path) } else { set.remove(url.path) }
        expandedStore = set.sorted().joined(separator: "\n")
    }

    /// A folder header. Library folders collapse with the existing set and can
    /// be taken off the sidebar. A sub-folder starts closed, and deleting it
    /// removes the directory.
    @ViewBuilder private func folderHeader(_ node: LibraryNode, depth: Int, libraryRoot: Bool) -> some View {
        let open = libraryRoot
            ? !collapsedFolders.contains(node.url.path)
            : isSubfolderOpen(node.url)
        HStack(spacing: 6) {
            Image(systemName: "folder")
                .foregroundStyle(.secondary)
                .imageScale(.small)
            if isEditing(node.url) {
                TextField("Folder", text: $folderEditText)
                    .textFieldStyle(.roundedBorder)
                    .focused($editingFocused)
                    .onSubmit { commitFolderEdit(node.url) }
                    .onExitCommand { editingFolderURL = nil }
            } else {
                Text(node.name)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Text("\(node.noteCount)")
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.leading, libraryRoot ? 0 : indent(depth))
        .padding(.trailing, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            guard !isEditing(node.url) else { return }
            withAnimation(.easeInOut(duration: 0.15)) {
                if libraryRoot {
                    setCollapsedKey(node.url.path, open)
                } else {
                    setSubfolderOpen(node.url, !open)
                }
            }
        }
        .contextMenu {
            Button("New Folder") { createFolder(in: node.url) }
            Button("Rename") { beginFolderEdit(node.url) }
            Button("Reveal in Finder") { store.reveal(node.url) }
            Button("Remove from Sidebar", role: .destructive) {
                if libraryRoot {
                    store.removeFolder(node.url)
                } else {
                    store.unlistFolder(node.url)
                }
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            drop(urls, into: node.url)
        }
        .dropDestination(for: SeriesDrag.self) { items, _ in
            drop(items.flatMap { $0.paths.map { URL(fileURLWithPath: $0) } }, into: node.url)
        } isTargeted: { targeted in
            dropTarget = targeted ? node.url : (dropTarget == node.url ? nil : dropTarget)
        }
        .background(dropTarget == node.url ? Color.accentColor.opacity(0.15) : Color.clear)
        .listRowSeparator(.hidden)
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder.badge.plus")
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(.secondary)
            Text("Start with a folder")
                .font(.headline)
            Text("Pick where Thread saves your transcripts.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Add Folder") { _ = store.addFolder() }
                .controlSize(.small)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// The note being transcribed, pinned at the top of Notes until it is a normal row.
    private var liveRecordingRow: some View {
        HStack(spacing: 6) {
            recordingMark
            Text(recordingTitle)
                .lineLimit(1)
        }
        .tag(SidebarItem.liveCurrent)
        .listRowSeparator(.hidden)
    }

    /// Blue waveform with the sweep in light mode. The toolbar keeps the red one.
    private var recordingMark: some View {
        Image(systemName: "waveform")
            .font(.system(size: 12, weight: .medium))
            .symbolEffect(.variableColor.iterative, options: .repeating)
            .foregroundStyle(colorScheme == .dark ? Color.white : Color.accentColor)
            .frame(width: 16)
    }

    private struct SidebarRow: Identifiable {
        enum Kind {
            case file(SessionFile)
            case series(String, [SessionFile])
        }
        let id: String
        let kind: Kind
    }

    /// Calendar notes that share a meeting name become one series once there are two.
    private func sidebarRows(_ files: [SessionFile], in folder: URL) -> [SidebarRow] {
        var grouped: [String: [SessionFile]] = [:]
        var order: [String] = []
        for file in files {
            if file.isSeriesDocument { continue }
            guard let name = file.seriesTitle else {
                order.append(file.url.path)
                continue
            }
            if grouped[name] == nil { order.append("series:\(name)") }
            grouped[name, default: []].append(file)
        }
        return order.compactMap { token in
            if token.hasPrefix("series:") {
                let name = String(token.dropFirst("series:".count))
                let members = (grouped[name] ?? []).sorted { $0.meetingDate > $1.meetingDate }
                if members.count >= 2 {
                    return SidebarRow(id: "\(folder.path)|\(name)", kind: .series(name, members))
                }
                if let only = members.first {
                    return SidebarRow(id: only.url.path, kind: .file(only))
                }
                return nil
            }
            guard let file = files.first(where: { $0.url.path == token }) else { return nil }
            return SidebarRow(id: file.url.path, kind: .file(file))
        }
    }

    private func seriesDate(_ file: SessionFile) -> String {
        file.meetingDate.formatted(date: .abbreviated, time: .shortened)
    }

    private func seriesKey(_ title: String, in folder: URL) -> String {
        "\(folder.path)|\(title)"
    }

    private var collapsedSeries: Set<String> {
        Set(collapsedSeriesStore.split(separator: "\n").map(String.init))
    }

    private func isSeriesCollapsed(_ title: String, in folder: URL) -> Bool {
        collapsedSeries.contains(seriesKey(title, in: folder))
    }

    private func toggleSeries(_ title: String, in folder: URL) {
        var set = collapsedSeries
        let key = seriesKey(title, in: folder)
        if set.contains(key) { set.remove(key) } else { set.insert(key) }
        collapsedSeriesStore = set.sorted().joined(separator: "\n")
    }

    private func seriesHeader(_ title: String, files: [SessionFile], depth: Int, folder: URL) -> some View {
        let seriesURL = store.seriesFileURL(title: title, in: folder)
        var paths = files.map(\.url.path)
        if FileManager.default.fileExists(atPath: seriesURL.path) {
            paths.append(seriesURL.path)
        }
        return HStack(spacing: 6) {
            Image(systemName: "doc.on.doc")
                .foregroundStyle(.secondary)
                .imageScale(.small)
                .frame(width: 16)
            Text(title)
                .lineLimit(1)
            Spacer(minLength: 8)
            Text("\(files.count)")
                .foregroundStyle(.tertiary)
                .monospacedDigit()
        }
        .padding(.leading, indent(depth))
        .padding(.trailing, 6)
        .contentShape(Rectangle())
        .onTapGesture {
            let seriesItem = SidebarItem.session(seriesURL)
            if isSeriesCollapsed(title, in: folder) {
                withAnimation(.easeInOut(duration: 0.15)) {
                    toggleSeries(title, in: folder)
                }
                openSeries(title: title, files: files, folder: folder)
            } else {
                let stay = nav.item
                withAnimation(.easeInOut(duration: 0.15)) {
                    toggleSeries(title, in: folder)
                }
                guard stay != seriesItem else { return }
                DispatchQueue.main.async {
                    if nav.item == seriesItem { nav.item = stay }
                }
            }
        }
        .draggable(SeriesDrag(paths: paths))
        .contextMenu {
            Menu("Move to") {
                ForEach(moveDestinations.filter { !store.sameFolder($0.url, folder) }, id: \.url) { dest in
                    Button(dest.title) {
                        for path in paths {
                            _ = moveURL(URL(fileURLWithPath: path), to: dest.url)
                        }
                    }
                }
            }
        }
        .tag(SidebarItem.session(seriesURL))
        .listRowSeparator(.hidden)
        .accessibilityLabel("\(title), \(files.count) notes")
    }

    private func openSeries(title: String, files: [SessionFile], folder: URL) {
        guard let url = store.upsertSeriesNote(title: title, in: folder, members: files.map(\.url)) else { return }
        onOpenSeries(url)
    }

    @ViewBuilder private func row(_ file: SessionFile, title: String? = nil) -> some View {
        if editingURL == file.url {
            TextField("Title", text: $editText)
                .textFieldStyle(.roundedBorder)
                .focused($editingFocused)
                .onSubmit { commitEdit(file) }
                .onExitCommand { editingURL = nil }
        } else {
            HStack(spacing: 6) {
                if isRecording, file.url == recordingURL {
                    recordingMark
                }
                Text(title ?? file.title)
                    .lineLimit(1)
            }
            .draggable(file.url)
                .contextMenu {
                Button("Rename") { beginEdit(file) }
                let parent = file.url.deletingLastPathComponent()
                let destinations = moveDestinations.filter { !store.sameFolder($0.url, parent) }
                if !destinations.isEmpty {
                    Menu("Move to") {
                        ForEach(destinations, id: \.url) { dest in
                            Button(dest.title) { move(file, to: dest.url) }
                        }
                    }
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([file.url])
                }
                if notesSyncEnabled && notesSync.folderReady {
                    Button(file.notesSynced ? "Resync to Notes" : "Send to Notes") {
                        syncNotes(file.url)
                    }
                    .disabled(notesSync.isBusy || isRecording)
                }
                Button("Delete", role: .destructive) { delete(file) }
            }
        }
    }

    private func syncNotes(_ url: URL) {
        if isRecording || notesSync.isBusy { return }
        notesSync.syncSession(at: url, store: store, account: notesSyncAccount)
    }

    private func beginEdit(_ file: SessionFile) {
        editText = file.title
        editingURL = file.url
        DispatchQueue.main.async { editingFocused = true }
    }

    private func commitEdit(_ file: SessionFile) {
        if let newURL = store.rename(file, to: editText) {
            onNoteMoved(file.url, newURL)
            if nav.item == .session(file.url) { nav.item = .session(newURL) }
        }
        editingURL = nil
    }

    private func delete(_ file: SessionFile) {
        if nav.item == .session(file.url) { nav.item = .home }
        onNoteDeleted(file.url)
        store.delete(file)
    }

    private func move(_ file: SessionFile, to folder: URL) {
        moveURL(file.url, to: folder)
    }

    @discardableResult
    private func drop(_ urls: [URL], into folder: URL) -> Bool {
        var moved = false
        for url in urls where url.pathExtension.lowercased() == "md" {
            if moveURL(url, to: folder) { moved = true }
        }
        return moved
    }

    @discardableResult
    private func moveURL(_ url: URL, to folder: URL) -> Bool {
        guard let dest = store.move(url, to: folder) else { return false }
        onNoteMoved(url, dest)
        if nav.item == .session(url) { nav.item = .session(dest) }
        return true
    }

    private var moveDestinations: [(url: URL, title: String)] {
        folderChoices(in: store, skipping: nil)
    }

    private func isEditing(_ url: URL) -> Bool {
        guard let editingFolderURL else { return false }
        return store.sameFolder(editingFolderURL, url)
    }

    private func createFolder(in parent: URL) {
        guard let created = store.createFolder(in: parent) else { return }
        reveal(parent)
        folderEditText = created.lastPathComponent
        editingFolderURL = created
        DispatchQueue.main.async { editingFocused = true }
    }

    /// Opens every folder from `url` up to its library root so a new folder
    /// is on screen.
    private func reveal(_ url: URL) {
        if store.isInbox(url) {
            setMyNotesCollapsed(false)
            return
        }
        if store.folders.contains(where: { store.sameFolder($0, url) }) {
            setCollapsedKey(url.path, false)
            return
        }
        setSubfolderOpen(url, true)
        let parent = url.deletingLastPathComponent()
        if parent.path != url.path { reveal(parent) }
    }

    private func beginFolderEdit(_ url: URL) {
        folderEditText = url.lastPathComponent
        editingFolderURL = url
        DispatchQueue.main.async { editingFocused = true }
    }

    private func commitFolderEdit(_ url: URL) {
        if let newURL = store.renameFolder(url, to: folderEditText) {
            retargetPaths(from: url, to: newURL)
            editingFolderURL = newURL
        }
        editingFolderURL = nil
    }

    private func retargetPaths(from old: URL, to new: URL) {
        func rewrite(_ raw: String) -> String {
            raw.split(separator: "\n").map { line -> String in
                let path = String(line)
                if path == old.path { return new.path }
                let prefix = old.path + "/"
                if path.hasPrefix(prefix) {
                    return new.path + path.dropFirst(old.path.count)
                }
                return path
            }.joined(separator: "\n")
        }
        collapsedStore = rewrite(collapsedStore)
        expandedStore = rewrite(expandedStore)
    }
}

// MARK: - Live detail

private struct SessionDetailView: View {
    @ObservedObject var capture: AudioCaptureController
    @ObservedObject var engine: AskEngine
    var pane: SessionPane = .transcript
    var showStartOverlay: Bool = false
    var extraLanguages: [String] = []
    var languageChoices: [NoteLanguages.Choice] = []
    var onExtraLanguages: ([String]) -> Void = { _ in }
    var onStart: () -> Void = {}
    /// Typed notes during a live session. Does not rebuild the window.
    var onLiveNotes: (String) -> Void = { _ in }
    /// When non-nil (compact idle), a search glass sits above Start; tapping it
    /// opens the pill inside the sidebar.
    var onSearch: (() -> Void)? = nil
    /// When non-nil (compact idle), an AI (sparkles) button sits under Start.
    var onAI: (() -> Void)? = nil
    /// When non-nil (compact idle, and the glossary has terms), a glossary button
    /// sits under the AI button.
    var onGlossary: (() -> Void)? = nil
    /// When non-nil (compact idle), an All Tasks button sits under Start.
    var onTasks: (() -> Void)? = nil
    /// Focus the notes editor on appear (used by the compact "New Note" compose).
    var autofocusNotes: Bool = false
    /// The file autosave is writing this session into, once it exists. The ask field
    /// keys its conversation to it; `finishLive` reuses the same file, so a question
    /// asked mid-meeting isn't cut off when the recording stops.
    var askURL: URL? = nil
    var showsAsk: Bool = false
    var askFocusRequest: Int = 0
    /// Recording consent is up. The page blurs the same way an open chat thread does.
    var consenting: Bool = false
    @Environment(\.colorScheme) private var scheme
    @State private var askThreadOpen = false
    /// Depth of the title band this view's safe area steps over. Both the clip that
    /// lets the panes fill the panel and the frost that covers them up there are cut
    /// to it, so it's measured rather than assumed — see `titleBandProbe`.
    @State private var titleBand: CGFloat = SessionDetailView.titleBandFallback

    var body: some View {
        VStack(spacing: 0) {
            if pane == .notes {
                ObservedNoteEditor(buffer: capture.noteBuffer,
                                   autofocus: autofocusNotes,
                                   onEnhanceBlock: engine.isAvailable ? enhanceBlock : nil,
                                   bottomInset: showsAsk ? NoteAskBar.clearance : 0,
                                   onEdit: onLiveNotes)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                TranscriptView(lines: capture.lines,
                               bottomInset: showsAsk ? NoteAskBar.clearance : 0)
            }
        }
        .padding(.bottom, showStartOverlay ? 0 : DetailPanel.contentBottom)
        // The panel is a background, not a container, so the panes were free to
        // scroll out through its rounded top and into the window's margin — a whole
        // line of transcript sat above the panel, on bare glass. Blur alone can't
        // help: it softens what's inside the band, not what escapes past it.
        //
        // Cut at the panel's own top edge rather than at the safe area, so the
        // transcript fills the panel and passes under the toolbar instead of stopping
        // short of it and leaving the top strip empty.
        .clippedToDetailPanel(!showStartOverlay,
                              topOverhang: titleBand - DetailPanel.top)
        // A recording has no title block to stop the transcript, so lines ran up
        // into the title bar and over the Transcript/Notes switcher.
        //
        // `scrollEdgeEffectStyle(.soft:)` is the system's answer to this, but it's
        // drawn by the bar, and this window hides its toolbar background and paints
        // its own glass — with no bar surface, the modifier renders nothing. Hence
        // our own band, which blurs whatever is behind it in the window rather than
        // blurring a second copy of the transcript: the panes update on every
        // recognized token, and rendering them twice for a 20pt strip isn't worth it.
        .overlay(alignment: .top) { topBlur }
        .background(alignment: .top) { titleBandProbe }
        // The meeting softens behind an open thread, and behind recording consent.
        // Asked for even mid-recording — reading an answer over a transcript that's
        // still scrolling is harder than losing sight of it for a moment.
        .blur(radius: (showsAsk && askThreadOpen) || consenting ? 14 : 0)
        .animation(.easeInOut(duration: 0.2), value: askThreadOpen)
        .animation(.easeInOut(duration: 0.2), value: consenting)
        .overlay(alignment: .bottom) { askBar }
        .navigationTitle("")
        .detailPanelBackground(inset: !showStartOverlay)
        // Only in the compact idle window (toolbar hidden): a glass Search button
        // above a glass Start button, both top-right. Recording expands the
        // window and Start/Stop moves to the toolbar (RecordButton).
        //
        // NOTE: these sit *below* the title-bar band on purpose. Pushing them up
        // into the title bar (ignoresSafeArea) put them inside the window-drag
        // region, which swallowed the click.
        .overlay(alignment: .topTrailing) {
            if showStartOverlay {
                VStack(spacing: 10) {
                    if let onSearch {
                        glassButton(systemName: "magnifyingglass", help: "Search notes", action: onSearch)
                    }
                    HStack(spacing: 4) {
                        NoteLanguageButton(selected: extraLanguages,
                                           choices: languageChoices,
                                           glass: true,
                                           onChange: onExtraLanguages)
                        glassButton(systemName: "waveform.badge.mic", help: "Start",
                                    emphasized: true, action: onStart)
                    }
                    if let onTasks {
                        glassButton(systemName: "checklist", help: "All Tasks", action: onTasks)
                    }
                    if let onAI {
                        glassButton(systemName: "message", help: "Ask AI", action: onAI)
                    }
                    if let onGlossary {
                        glassButton(systemName: "textformat.abc", help: "Glossary", action: onGlossary)
                    }
                }
                .padding(.trailing, 13)
                .padding(.top, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
        }
    }

    @ViewBuilder private var askBar: some View {
        if showsAsk {
            NoteAskBar(url: askURL, engine: engine,
                       evidence: askEvidence,
                       focusRequest: askFocusRequest, threadOpen: $askThreadOpen)
                .clipShape(RoundedRectangle(cornerRadius: DetailPanel.radius,
                                            style: .continuous))
                .padding(showStartOverlay ? EdgeInsets() : DetailPanel.insets)
        }
    }

    /// How far the frost carries on past the toolbar before it clears. A visual
    /// effect view blurs at a fixed radius, so only its opacity can ramp: full
    /// strength meeting none in 20pt reads as a line drawn across the note however
    /// smooth the gradient between them, which is why this is most of the band.
    private static let topBlurFalloff: CGFloat = 56

    /// Stands in until the probe reports, and if it never does. Toolbar items centre
    /// themselves in a 52pt band, which is the figure the rest of the toolbar's
    /// offsets are tuned against.
    private static let titleBandFallback: CGFloat = 52

    /// A toolbar's safe area isn't published anywhere, so this steps out of it and
    /// asks: inside a view that ignores the top inset, the proxy reports how deep it
    /// was. Zero is discarded rather than trusted — a band of no depth would cut the
    /// panes above the panel, which is the failure this whole treatment exists to fix.
    private var titleBandProbe: some View {
        Color.clear
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { inset in
                if inset > 0 { titleBand = inset }
            }
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
    }

    /// Covers the strip the transcript passes through, then eases that cover away.
    /// Light uses the solid card color. Dark uses the note's own glass, so the
    /// wallpaper shows through instead of a flat gray slab.
    @ViewBuilder private var topBlur: some View {
        if !showStartOverlay {
            let hold = titleBand - DetailPanel.top
            let height = hold + Self.topBlurFalloff
            let shape = UnevenRoundedRectangle(topLeadingRadius: DetailPanel.radius,
                                               bottomLeadingRadius: 0,
                                               bottomTrailingRadius: 0,
                                               topTrailingRadius: DetailPanel.radius,
                                               style: .continuous)
            Group {
                if scheme == .dark {
                    VisualEffectView(material: .sidebar)
                        .mask {
                            shape.fill(
                                LinearGradient(gradient: Self.topFade(color: .black, hold: hold / max(height, 1)),
                                               startPoint: .top, endPoint: .bottom)
                            )
                        }
                } else {
                    shape.fill(
                        LinearGradient(gradient: Self.topFade(color: Self.panelFadeColor(scheme), hold: hold / max(height, 1)),
                                       startPoint: .top, endPoint: .bottom)
                    )
                }
            }
            .frame(height: height)
            .clipShape(shape)
            .padding(.horizontal, DetailPanel.leading)
            .padding(.top, DetailPanel.top)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
    }

    fileprivate static func panelFadeColor(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(nsColor: .windowBackgroundColor) : Color(white: 0.985)
    }

    /// Solid over the toolbar, then eased away below it.
    private static func topFade(color: Color, hold: CGFloat) -> Gradient {
        let rest = 1 - hold
        return Gradient(stops: [
            .init(color: color, location: 0),
            .init(color: color, location: max(hold, 0)),
            .init(color: color.opacity(0.55), location: hold + rest * 0.35),
            .init(color: color.opacity(0.18), location: hold + rest * 0.68),
            .init(color: color.opacity(0), location: 1)
        ])
    }

    /// What the ask field answers from during a recording: nothing is on disk yet
    /// worth reading, so it's the live transcript plus whatever has been typed.
    private func askEvidence() -> AskEngine.NoteEvidence {
        let live = capture.entries
            .map { entry -> String in
                if let name = entry.speakerName,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "\(name): \(entry.text)"
                }
                return "\(entry.speaker.rawValue): \(entry.text)"
            }
            .joined(separator: "\n")
        return AskEngine.NoteEvidence(
            title: askURL?.deletingPathExtension().lastPathComponent ?? "This meeting",
            notes: capture.notes,
            transcript: live,
            pending: capture.isActive ? SavedSessionView.spokenNow(capture) : "",
            isRecording: capture.isActive
        )
    }

    /// Inline collaborator hook for the live session's notes: enhances a hovered
    /// block grounded in the recording captured so far (committed lines only, no
    /// still-changing volatile partials). Notes live in `capture.notes`, so the
    /// commit routes through the same source the recorder autosaves.
    private func enhanceBlock(_ block: String,
                              onPartial: @escaping (String) -> Void) async -> String? {
        let live = capture.entries
            .map { entry -> String in
                if let n = entry.speakerName,
                   !n.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "\(n): \(entry.text)"
                }
                return "\(entry.speaker.rawValue): \(entry.text)"
            }
            .joined(separator: "\n")
        return await engine.enhanceBlock(block, transcript: live) { partial in
            onPartial(partial)
        }
    }

    /// `emphasized` is Start: it keeps the accent glyph so the one button that begins a
    /// recording still reads as the primary action, and gets a pale disc to carry it,
    /// since accent-on-dark is exactly what the white glyphs were moved away from.
    private func glassButton(systemName: String, help: String, emphasized: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(emphasized ? AnyShapeStyle(Color.accentColor)
                                            : AnyShapeStyle(plainGlyph))
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .background {
            if emphasized {
                Circle().fill(.white.opacity(0.75))
            } else if let scrim = compactButtonScrim {
                Circle().fill(scrim)
            }
        }
        .glassEffect(AppAppearance.glass(interactive: true), in: .circle)
        .help(help)
    }

    /// White carries these over the dark scrim, but in light mode the scrim is pale and
    /// white glyphs all but disappeared into it — dark grey is what reads there.
    private var plainGlyph: Color {
        scheme == .dark ? .white : Color(white: 0.25)
    }

    /// The compact window has no panel behind these, so under Clear glass they float
    /// on whatever the window is over and the accent glyphs have to fight it. Layering
    /// the note panel's scrim over the glass — the same trick `detailPanelBackground`
    /// uses — gives them a surface of their own; tinting the glass instead barely
    /// darkened it. Tinted's regular glass is opaque enough on its own.
    private var compactButtonScrim: Color? {
        AppAppearance.liquidGlass
            ? Color(nsColor: .windowBackgroundColor).opacity(0.6)
            : nil
    }
}

/// Presents meeting prompts on the notch without adding more modifiers to
/// `ContentView.body`, which is already at the type-checker's limit.
private struct MeetingNotchBridge: View {
    @ObservedObject var meetings: MeetingDetector
    @ObservedObject var notch: NotchModel
    var onRevealRecording: () -> Void = {}

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .onChange(of: meetings.clearEndPromptID) { _, _ in
                if case .meeting(.ended) = notch.mode { notch.dismiss() }
            }
            .onChange(of: notch.revealRecordingNote) { _, reveal in
                if reveal { onRevealRecording() }
            }
            .onAppear {
                if notch.revealRecordingNote { onRevealRecording() }
            }
            .onChange(of: meetings.notchPromptID) { _, _ in
                guard let prompt = meetings.notchPrompt else { return }
                notch.meetingIcon = meetings.meetingIcon
                notch.startingTitle = meetings.startingMeeting?.title ?? ""
                notch.startingDetail = meetings.startingMeeting?.detail ?? ""
                notch.startingJoinURL = meetings.startingMeeting?.joinURL
                notch.badgeTitle = meetings.startingMeeting?.title
                    ?? meetings.detected?.title ?? "Meeting"
                notch.badgeStart = meetings.startingMeeting?.start
                notch.badgeEnd = meetings.startingMeeting?.end
                if notch.joinedFromCalendar { return }
                notch.badgeShowsConsent = false
                // End & Summarize is only for a transcription still running.
                // Stopping it yourself, then leaving, stays quiet.
                if prompt == .ended, notch.capture?.isActive != true { return }
                notch.mode = .meeting(prompt)
                NotchController.shared.presentPrompt()
            }
    }
}

// MARK: - Meeting context

private struct MeetingContextCard: View {
    var body: some View {
        HStack(spacing: 10) {
            Image("GoogleMeet")
                .resizable()
                .interpolation(.high)
                .frame(width: 28, height: 28)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text("Google Meet on Chrome")
                    .font(.system(size: 13, weight: .semibold))
                Text("In Chrome: View > Developer > Allow JavaScript from Apple Events")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .glassEffect(AppAppearance.glass(), in: .rect(cornerRadius: 14))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.primary.opacity(0.1), lineWidth: 1)
        }
    }
}

// MARK: - Recording consent

private struct RecordingConsentPanel: View {
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @AccessibilityFocusState private var headingFocused: Bool

    var body: some View {
        ZStack {
            // Blocks the note until the user makes a deliberate choice. The
            // toolbar and sidebar stay put, the same way chat does. Unlike
            // Ask, clicking the note does not accept or dismiss this reminder.
            Color.clear
                .contentShape(Rectangle())

            GeometryReader { geometry in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Get consent from everyone")
                            .font(.system(size: 18, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityFocused($headingFocused)
                        Text("Before starting, notify everyone that:")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        consentLine(
                            "This meeting is being recorded for transcription."
                        )
                        consentLine("No audio is retained.")
                        consentLine(
                            "Thread processes and stores the transcript locally "
                                + "on this device only."
                        )
                        consentLine(
                            "Anyone may object at any time. If they do, you are "
                                + "responsible for stopping the transcription "
                                + "immediately."
                        )
                    }

                    Text(
                        "Users are solely responsible for ensuring compliance "
                            + "with applicable local laws, including obtaining "
                            + "necessary consents prior to recording or "
                            + "summarizing audio/meetings."
                    )
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 9) {
                        Spacer()
                        Button("Cancel", action: onCancel)
                            .buttonStyle(.bordered)
                            .controlSize(.large)
                            .keyboardShortcut(.cancelAction)
                        Button(
                            "I’ve notified everyone — Start",
                            action: onConfirm
                        )
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                    }
                    }
                    .padding(20)
                    .frame(maxWidth: 500, alignment: .leading)
                    .frame(
                        maxWidth: .infinity,
                        minHeight: geometry.size.height
                    )
                }
                .scrollIndicators(.hidden)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityAddTraits(.isModal)
        .onExitCommand(perform: onCancel)
        .onAppear { headingFocused = true }
    }

    private func consentLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 12))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - The note's own chat

/// This note's conversation: one text field floating at the foot of the transcript
/// and notes panes, always ready to type in, which grows a thread above itself once
/// you send.
///
/// Floating rather than docked because an inset bar would take ~40pt out of every
/// note and put the panes back in the rounded-corner clearance fight; the panes pad
/// their content by `clearance` instead, so the last line can still be scrolled
/// clear of the field.
///
/// Everything asked here is scoped to this one note, which is what lets the surface
/// stay this small: no scope chip to reason about, and no citations to follow, since
/// every source would be the note already on screen.
private struct NoteAskBar: View {
    /// The note's file, which the conversation is keyed to. Nil for the first
    /// seconds of a new recording, before anything has been said or typed for
    /// autosave to write a file — the conversation moves onto it when it appears.
    let url: URL?
    @ObservedObject var engine: AskEngine
    /// What the question is answered from, gathered by the host view: it's the one
    /// that knows about the note's segments and any recording feeding them.
    var evidence: () -> AskEngine.NoteEvidence
    /// Bumped by ⌘L to focus the field without reaching for the mouse.
    var focusRequest: Int
    /// True while the thread is open. Owned by the parent because what it does is
    /// blur the panes, and the panes aren't ours to blur from in here.
    @Binding var threadOpen: Bool

    /// What the panes leave clear at the bottom for the field.
    static let clearance: CGFloat = 46
    /// Narrow enough to read as a field at the foot of the note rather than a second
    /// pane. Home uses the same width.
    fileprivate static let width: CGFloat = 380
    /// Past this the conversation scrolls. The cap is the space above the field,
    /// so a long thread can reach the top of the note instead of stopping short.
    private static let fieldAllowance: CGFloat = 72

    @Environment(\.colorScheme) private var scheme
    @State private var query = ""
    @State private var turns: [Turn] = []
    @State private var focusTick = 0
    @State private var streamTask: Task<Void, Never>?
    @State private var contentHeight: CGFloat = 0

    private struct Turn: Identifiable {
        enum Role { case you, ai }
        let id = UUID()
        var role: Role
        var text: String
        var isThinking = false
    }

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                dismissCatcher
                content(maxThread: max(geo.size.height - Self.fieldAllowance, 80))
                    .padding(.horizontal, 20)
                    .padding(.bottom, 12)
            }
        }
        .onChange(of: focusRequest) { _, _ in focusTick += 1 }
        .onChange(of: url) { old, new in
            // A new recording's file appears a few seconds in; the conversation
            // started before it moves onto that file, so stopping the recording
            // doesn't interrupt it mid-thread.
            if old == nil, let new {
                engine.noteConversationMoved(from: Self.draftKey, to: new)
            } else if old != new {
                discard(old)
            }
        }
        .onDisappear {
            streamTask?.cancel()
            discard(url)
        }
    }

    /// Where a conversation is keyed until the note has a file of its own.
    private static let draftKey = URL(fileURLWithPath: "/thread/live-draft")

    private var conversationKey: URL { url ?? Self.draftKey }

    /// Asking is a one-off: nothing is written to the note or anywhere else, and
    /// leaving the note ends the conversation. The model's memory of it goes at the
    /// same moment as the turns on screen — a session that outlived the visible
    /// thread would answer follow-ups about a conversation the user can't see.
    private func discard(_ key: URL?) {
        engine.forgetNoteConversation(key ?? Self.draftKey)
        turns = []
        threadOpen = false
    }

    /// Clicking the blurred note closes the thread but keeps it, so glancing back at
    /// what you were asking about costs nothing.
    private var dismissCatcher: some View {
        Color.clear
            .contentShape(Rectangle())
            .allowsHitTesting(threadOpen)
            .onTapGesture(perform: close)
    }

    /// No card around the conversation: the blur behind it is what separates it from
    /// the note, and a card only added an empty rectangle whenever the answers were
    /// shorter than it was.
    @ViewBuilder private func content(maxThread: CGFloat) -> some View {
        if threadOpen && !turns.isEmpty {
            VStack(spacing: 8) {
                thread(maxHeight: maxThread)
                inputBar.frame(maxWidth: Self.width)
            }
            .frame(maxWidth: .infinity)
            .onExitCommand(perform: close)
        } else {
            inputBar.frame(maxWidth: Self.width)
        }
    }

    /// Sized to the turns, up to the top of the note. Taller than that, it scrolls.
    private func thread(maxHeight: CGFloat) -> some View {
        ScrollView {
            turnList
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: {
                    contentHeight = $0
                }
        }
        .defaultScrollAnchor(.bottom)
        .scrollIndicators(.hidden)
        .frame(height: min(max(contentHeight, 1), maxHeight))
    }

    private var turnList: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(turns) { turnView($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 8)
        .padding(.bottom, 8)
    }

    /// The answer and its thinking dots, drawn on the blurred note behind them. White
    /// carries over a dark note, but over a light one it dissolved into the page — dark
    /// grey is what reads there, and it matches the glyph treatment in compact mode.
    private var answerTint: Color {
        scheme == .dark ? .white : Color(white: 0.25)
    }

    @ViewBuilder private func turnView(_ turn: Turn) -> some View {
        if turn.role == .you {
            Text(turn.text)
                .font(.body)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
        } else if turn.isThinking && turn.text.isEmpty {
            ThinkingDots(tint: answerTint)
        } else {
            AnswerText(
                text: turn.text,
                tint: turn.text == CloudLLM.setupHint
                    ? Color(nsColor: .systemRed) : answerTint
            )
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var inputBar: some View {
        HStack(spacing: 8) {
            leadingActions
            AIInputField(text: $query,
                         placeholder: "Ask anything",
                         focusTick: focusTick,
                         onSubmit: send,
                         onBackspaceEmpty: {})
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty)
            .opacity(trimmed.isEmpty ? 0.4 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // The same bare glass as the panel's ask field, with no scrim of its own: a
        // darkening one turned this into a slab laid on the note, and the two fields
        // should read as the same control wherever it appears.
        .glassEffect(AppAppearance.glass(interactive: true), in: .capsule)
        // Over a light note the glass alone left no edge to aim at, so the field was
        // easy to miss until you clicked into it.
        .overlay {
            Capsule().strokeBorder(.primary.opacity(scheme == .dark ? 0.12 : 0.18),
                                   lineWidth: 1)
        }
        .onExitCommand(perform: close)
    }

    /// Closing sits in the field rather than over the conversation: it's where the hand
    /// already is, and above a short thread it floated halfway up the note. Closed, the
    /// field carries nothing but the question — the thread comes back with the next
    /// answer.
    @ViewBuilder private var leadingActions: some View {
        if threadOpen {
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Close")
        }
    }

    /// Keeps the thread and any half-typed question — closing is a glance back at the
    /// note, not a dismissal.
    private func close() {
        withAnimation(.easeInOut(duration: 0.2)) { threadOpen = false }
    }

    private func send() {
        let text = trimmed
        guard !text.isEmpty else { return }
        withAnimation(.easeInOut(duration: 0.2)) { threadOpen = true }
        turns.append(Turn(role: .you, text: text))
        turns.append(Turn(role: .ai, text: "", isThinking: true))
        let answer = turns.count - 1
        query = ""
        focusTick += 1

        streamTask?.cancel()
        let events = engine.askNote(text, note: conversationKey, evidence: evidence())
        streamTask = Task { @MainActor in
            for await event in events {
                guard answer < turns.count else { break }
                switch event {
                case .sources:
                    break // Always this note, so there is nothing to cite.
                case .answer(let text):
                    turns[answer].text = text
                    turns[answer].isThinking = false
                case .failed(let reason):
                    turns[answer].text = reason
                    turns[answer].isThinking = false
                }
            }
            if answer < turns.count, turns[answer].isThinking {
                turns[answer].isThinking = false
                if turns[answer].text.isEmpty {
                    turns[answer].text = "I couldn't find an answer in this note."
                }
            }
        }
    }
}

// MARK: - AI prompt panel

/// Open tasks gathered for the chat. The full list is kept so checking one
/// does not erase tasks that are already done.
private struct ChatTaskRef: Equatable, Identifiable {
    let noteURL: URL
    let noteTitle: String
    let taskID: UUID
    var id: String { noteURL.path + taskID.uuidString }
}

/// A larger task. The refs are the real checkboxes underneath it.
private struct ChatTaskGroup: Identifiable, Equatable {
    var id: String
    var title: String
    var owner: String
    var refs: [ChatTaskRef]
}

private struct ChatTaskNote: Identifiable, Equatable {
    let url: URL
    let title: String
    var tasks: [TaskItem]
    /// Tasks that were open when the card opened, so a check stays visible.
    var shown: Set<UUID>
    var id: URL { url }

    var visible: [TaskItem] { tasks.filter { shown.contains($0.id) } }
    var remaining: Int { visible.filter { !$0.done }.count }
}

private struct ChatTasks: Equatable {
    var notes: [ChatTaskNote]
    var summary: String
    var groups: [ChatTaskGroup]
    /// False while the grouping call is still running.
    var settled = false

    var remaining: Int { notes.reduce(0) { $0 + $1.remaining } }

    func countSummary() -> String {
        let taskWord = remaining == 1 ? "task" : "tasks"
        let noteWord = notes.count == 1 ? "note" : "notes"
        return "\(remaining) open \(taskWord) in \(notes.count) \(noteWord)."
    }

    func task(for ref: ChatTaskRef) -> TaskItem? {
        notes.first { $0.url == ref.noteURL }?.tasks.first { $0.id == ref.taskID }
    }

    func remaining(in group: ChatTaskGroup) -> Int {
        group.refs.filter { ref in
            guard let task = task(for: ref) else { return false }
            return !task.done
        }.count
    }

    /// The group whose title or tasks share the most words with this task.
    func bestGroupIndex(for text: String) -> Int? {
        let words = Self.meaningfulWords(text)
        guard !words.isEmpty else { return nil }
        var best: (index: Int, score: Int)?
        for (index, group) in groups.enumerated() {
            var score = words.intersection(Self.meaningfulWords(group.title)).count * 2
            for ref in group.refs.prefix(4) {
                guard let task = task(for: ref) else { continue }
                score += words.intersection(Self.meaningfulWords(task.text)).count
            }
            guard score > 0 else { continue }
            if best == nil || score > best!.score { best = (index, score) }
        }
        return best?.index
    }

    private static func meaningfulWords(_ text: String) -> Set<String> {
        Set(normalize(text).split(separator: " ").map(String.init).filter { $0.count > 3 })
    }

    /// One closed group per note, used when the model does not answer.
    func noteGroups() -> [ChatTaskGroup] {
        notes.map { note in
            ChatTaskGroup(
                id: note.url.path,
                title: note.title,
                owner: "",
                refs: note.visible.map {
                    ChatTaskRef(noteURL: note.url, noteTitle: note.title, taskID: $0.id)
                }
            )
        }
    }

    /// The numbered lines the model sees, in the same order as `catalog`.
    func numberedLines() -> (lines: [String], catalog: [ChatTaskRef]) {
        var lines: [String] = []
        var catalog: [ChatTaskRef] = []
        for note in notes {
            for task in note.visible {
                catalog.append(ChatTaskRef(noteURL: note.url, noteTitle: note.title, taskID: task.id))
                lines.append("\(catalog.count). \(task.text)")
            }
        }
        return (lines, catalog)
    }

    /// Fills groups from the model's JSON. Note-titled groups and Other are ignored,
    /// so those tasks stay unplaced for another pass. Returns how many tasks are placed.
    mutating func absorb(_ modelText: String, catalog: [ChatTaskRef], assignOnly: Bool = false) -> Int {
        guard let parsed = Self.parseGroups(modelText) else { return placedCount(in: catalog) }
        if !parsed.summary.isEmpty { summary = parsed.summary }
        let banned = Set(notes.map { Self.normalize($0.title) })
        var placed = Set(groups.flatMap { $0.refs.map(\.id) })
        for raw in parsed.groups {
            let owner = Self.cleanOwner(raw.owner)
            var title = raw.title
            let recovered = Self.cleanTitle(&title, owner: owner)
            let person = owner.isEmpty ? recovered : owner
            guard !title.isEmpty, title.caseInsensitiveCompare("Other") != .orderedSame else { continue }
            guard title.split(separator: " ").count >= 2 else { continue }
            guard !banned.contains(Self.normalize(title)) else { continue }
            let candidates = raw.numbers.compactMap { number -> ChatTaskRef? in
                guard number >= 1, number <= catalog.count else { return nil }
                return catalog[number - 1]
            }
            guard !candidates.isEmpty else { continue }
            if Self.repeatsTask(title, refs: candidates, in: self) { continue }
            let key = Self.normalize(title)
            let existing = groups.firstIndex(where: { Self.normalize($0.title) == key })
            if assignOnly, existing == nil { continue }
            let refs = candidates.filter { placed.insert($0.id).inserted }
            guard !refs.isEmpty else { continue }
            if let existing {
                groups[existing].refs.append(contentsOf: refs)
                if groups[existing].owner.isEmpty { groups[existing].owner = person }
            } else {
                groups.append(ChatTaskGroup(
                    id: "group-\(groups.count)-\(key)",
                    title: title,
                    owner: person,
                    refs: Array(refs)
                ))
            }
        }
        return placedCount(in: catalog)
    }

    func unplacedNumbers(in catalog: [ChatTaskRef]) -> [Int] {
        let placed = Set(groups.flatMap { $0.refs.map(\.id) })
        return catalog.enumerated().compactMap { offset, ref in
            placed.contains(ref.id) ? nil : offset + 1
        }
    }

    func placedCount(in catalog: [ChatTaskRef]) -> Int {
        catalog.count - unplacedNumbers(in: catalog).count
    }

    /// The summary is the groups on screen, so it cannot mention work that has no row.
    func summaryFromGroups() -> String {
        let parts = groups.map(\.title)
        guard !parts.isEmpty else { return "" }
        if parts.count == 1 { return parts[0] }
        let shown = parts.prefix(4)
        if parts.count <= 4 {
            let head = shown.dropLast().joined(separator: ", ")
            return "\(head), and \(shown.last ?? "")"
        }
        return shown.joined(separator: ", ") + ", and \(parts.count - 4) more"
    }

    private struct ParsedGroup {
        var title: String
        var owner: String
        var numbers: [Int]
    }

    private static func parseGroups(_ modelText: String) -> (summary: String, groups: [ParsedGroup])? {
        guard let start = modelText.firstIndex(of: "{"),
              let end = modelText.lastIndex(of: "}"),
              start <= end,
              let data = String(modelText[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        let rawGroups: [[String: Any]]
        if let typed = object["groups"] as? [[String: Any]] {
            rawGroups = typed
        } else if let loose = object["groups"] as? [Any] {
            rawGroups = loose.compactMap { $0 as? [String: Any] }
        } else {
            return nil
        }
        let parsed = rawGroups.compactMap { raw -> ParsedGroup? in
            let title = (raw["title"] as? String) ?? ""
            guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return ParsedGroup(
                title: title,
                owner: (raw["owner"] as? String) ?? "",
                numbers: numbers(in: raw["tasks"])
            )
        }
        guard !parsed.isEmpty else { return nil }
        let summary = (object["summary"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (summary, parsed)
    }

    /// Theme names from a naming pass. Note titles and one-word leftovers are dropped.
    static func themeNames(from modelText: String, banned: Set<String>) -> [String] {
        guard let start = modelText.firstIndex(of: "{"),
              let end = modelText.lastIndex(of: "}"),
              start <= end,
              let data = String(modelText[start...end]).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        var raw: [String] = []
        if let themes = object["themes"] as? [String] {
            raw = themes
        } else if let themes = object["themes"] as? [Any] {
            raw = themes.compactMap { $0 as? String }
        } else if let groups = object["groups"] as? [[String: Any]] {
            raw = groups.compactMap { $0["title"] as? String }
        }
        var seen: Set<String> = []
        var names: [String] = []
        for theme in raw {
            let title = theme.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = normalize(title)
            guard !title.isEmpty, !banned.contains(key), seen.insert(key).inserted else { continue }
            guard title.caseInsensitiveCompare("Other") != .orderedSame else { continue }
            guard title.split(separator: " ").count >= 3 else { continue }
            names.append(title)
        }
        return names
    }

    private static func numbers(in value: Any?) -> [Int] {
        guard let items = value as? [Any] else { return [] }
        return items.compactMap { item in
            if let number = item as? Int { return number }
            if let number = item as? NSNumber { return number.intValue }
            if let text = item as? String { return Int(text) }
            return nil
        }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// The title is only the work. A pipe, or a person after one, is not part of it.
    private static func cleanTitle(_ title: inout String, owner: String) -> String {
        let pieces = title.components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let first = pieces.first else {
            title = ""
            return ""
        }
        title = first
        let extra = pieces.dropFirst().first { looksLikeName($0) } ?? ""
        return owner.isEmpty ? extra : ""
    }

    private static func cleanOwner(_ raw: String) -> String {
        let pieces = raw.components(separatedBy: "|")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { looksLikeName($0) }
        return pieces.first ?? ""
    }

    private static func looksLikeName(_ text: String) -> Bool {
        let words = text.split(separator: " ").map(String.init)
        guard (1...4).contains(words.count) else { return false }
        return words.allSatisfy { word in
            guard let first = word.first else { return false }
            return first.isUppercase
        }
    }

    /// A one-task group whose title is the task itself is not a grouping.
    private static func repeatsTask(_ title: String, refs: [ChatTaskRef], in tasks: ChatTasks) -> Bool {
        guard refs.count == 1, let task = tasks.task(for: refs[0]) else { return false }
        let named = normalize(title)
        let spoken = normalize(task.text)
        guard !named.isEmpty, !spoken.isEmpty else { return false }
        return spoken == named || spoken.hasPrefix(named) || named.hasPrefix(spoken)
    }

    @MainActor
    static func load(from store: SessionStore) -> ChatTasks {
        var notes: [ChatTaskNote] = []
        for group in store.groups {
            for file in group.files where !file.isSeriesDocument {
                let tasks = store.loadTasks(file.url)
                let open = tasks.filter { !$0.done }
                guard !open.isEmpty else { continue }
                notes.append(ChatTaskNote(
                    url: file.url,
                    title: file.title,
                    tasks: tasks,
                    shown: Set(open.map(\.id))
                ))
            }
        }
        return ChatTasks(notes: notes, summary: "", groups: [], settled: false)
    }
}

private struct AIMessage: Identifiable {
    enum Role { case you, ai }
    let id = UUID()
    let role: Role
    var text: String
    var isThinking: Bool = false
    var sources: [AskSource] = []
    /// The import reading, drawn under the reply. Only the latest one is set.
    var review: ImportReview? = nil
    /// Open tasks drawn under the reply, with checkboxes that write the note.
    var tasks: ChatTasks? = nil
}

/// Floating "Ask AI" surface. Starts as a lone glass pill centered in the
/// detail area; after the first send it grows into a glass card whose bottom
/// wraps around the same input pill (Granola-style). UI only for now — sending
/// echoes the query and shows a placeholder response.
private struct AIPanel: View {
    @Binding var isPresented: Bool
    @ObservedObject var engine: AskEngine
    @ObservedObject var store: SessionStore
    /// The saved note in view, if any. Present → the `@ current note` chip is
    /// offered and scopes the query to that file; nil → scope is all notes.
    let currentNoteURL: URL?
    /// A question typed on Home. Consumed once, then the panel runs it.
    @Binding var seed: String
    /// Opens a note (from a citation / source chip) in the main window.
    let onOpenNote: (URL) -> Void
    /// Home only. Files a confirmed import.
    let onCommitImport: (ImportCommit) -> URL?
    /// Home asks this instead of a question. The panel answers it itself.
    static let importPrompt = "\u{1}import"
    static let tasksPrompt = "\u{1}tasks"
    static let decisionsPrompt = "\u{1}decisions"
    @State private var query = ""
    @State private var messages: [AIMessage] = []
    @State private var hasScope: Bool
    /// The next message is the transcript to read, after the paste prompt.
    @State private var awaitingPaste = false
    /// The reading on screen. Chat replies edit it until confirm.
    @State private var importReview: ImportReview?
    @State private var hoveringChip = false
    @State private var focusTick = 0
    @State private var streamTask: Task<Void, Never>?

    init(isPresented: Binding<Bool>, engine: AskEngine, store: SessionStore,
         currentNoteURL: URL?,
         seed: Binding<String>, onOpenNote: @escaping (URL) -> Void,
         onCommitImport: @escaping (ImportCommit) -> URL? = { _ in nil }) {
        _isPresented = isPresented
        self.engine = engine
        self.store = store
        self.currentNoteURL = currentNoteURL
        _seed = seed
        self.onOpenNote = onOpenNote
        self.onCommitImport = onCommitImport
        _hasScope = State(initialValue: currentNoteURL != nil)
    }

    private var trimmed: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .bottom) {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: close)

                VStack(spacing: 8) {
                    if !messages.isEmpty {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 10) {
                                ForEach(messages) { messageView($0) }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 8)
                            .padding(.bottom, 8)
                        }
                        .defaultScrollAnchor(.bottom)
                        .scrollIndicators(.hidden)
                        .frame(maxHeight: max(geo.size.height - 120, 80))
                    }
                    inputBar
                        .frame(width: NoteAskBar.width)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 12)
                .frame(maxWidth: .infinity, alignment: .bottom)
            }
        }
        .onExitCommand(perform: close)
        .onAppear {
            focusTick += 1
            consumeSeed()
        }
        .onChange(of: seed) { _, _ in consumeSeed() }
        .onDisappear { streamTask?.cancel() }
    }

    @ViewBuilder private var inputBar: some View {
        inputControls
            .glassEffect(
                AppAppearance.glass(interactive: true),
                in: RoundedRectangle(cornerRadius: awaitingPaste ? 14 : 22, style: .continuous)
            )
            .animation(.easeInOut(duration: 0.22), value: awaitingPaste)
    }

    private var inputControls: some View {
        HStack(alignment: awaitingPaste ? .bottom : .center, spacing: 10) {
            if hasScope { scopeChip }
            if awaitingPaste {
                ImportPasteBox(text: $query, focusTick: focusTick, onSubmit: send)
                    .frame(height: 96)
            } else {
                AIInputField(text: $query,
                             placeholder: importReview == nil ? "Ask anything" : "Adjust or confirm",
                             focusTick: focusTick,
                             onSubmit: send,
                             onBackspaceEmpty: {
                                 if hasScope { hasScope = false }
                             })
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button(action: send) {
                Image(systemName: "arrow.up")
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 26, height: 26)
                    .background(Circle().fill(Color.accentColor))
            }
            .buttonStyle(.plain)
            .disabled(trimmed.isEmpty)
            .opacity(trimmed.isEmpty ? 0.4 : 1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // Hovering swaps the leading "@" for an "x"; clicking (or backspace on an
    // empty field) removes it.
    private var scopeChip: some View {
        Button { hasScope = false } label: {
            HStack(spacing: 3) {
                Image(systemName: hoveringChip ? "xmark" : "at")
                    .font(.system(size: 10, weight: .semibold))
                Text("current note")
                    .font(.caption)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Capsule().fill(.quaternary))
        }
        .buttonStyle(.plain)
        .onHover { hoveringChip = $0 }
    }

    @ViewBuilder private func messageView(_ message: AIMessage) -> some View {
        if message.role == .you {
            Text(message.text)
                .font(.body)
                .foregroundStyle(.primary)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .multilineTextAlignment(.trailing)
        } else {
            VStack(alignment: .leading, spacing: 5) {
                if message.isThinking && message.text.isEmpty {
                    ThinkingDots(tint: Color(nsColor: .systemBlue))
                } else if !message.text.isEmpty {
                    AnswerText(
                        text: message.text,
                        tint: message.text == CloudLLM.setupHint
                            ? Color(nsColor: .systemRed) : .primary
                    )
                }
                if let review = message.review {
                    ImportReviewCard(review: review, onConfirm: { commit(review) })
                }
                if let tasks = message.tasks {
                    OpenTasksCard(tasks: tasks, onOpenNote: onOpenNote) { url, task in
                        toggleTask(url, task)
                    }
                }
                if !message.sources.isEmpty {
                    FlowLayout(spacing: 6) {
                        ForEach(Array(message.sources.enumerated()), id: \.element.id) { index, source in
                            Button { onOpenNote(source.url) } label: {
                                HStack(spacing: 4) {
                                    Text("\(index + 1)")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(Color(nsColor: .systemBlue))
                                    Text(source.title)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule().fill(.quaternary))
                            }
                            .buttonStyle(.plain)
                            .help("Open \(source.title)")
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Home types into its own field. Once that question arrives, this panel
    /// asks it and shows the thread.
    private func consumeSeed() {
        let text = seed
        guard !text.isEmpty else { return }
        seed = ""
        if text == Self.importPrompt {
            messages.append(AIMessage(role: .you, text: "Import transcript"))
            messages.append(AIMessage(role: .ai, text: "Paste a transcript"))
            awaitingPaste = true
            focusTick += 1
            return
        }
        if text == Self.tasksPrompt {
            messages.append(AIMessage(role: .you, text: "Open tasks"))
            startTasks()
            return
        }
        if text == Self.decisionsPrompt {
            messages.append(AIMessage(role: .you, text: "Recent decisions"))
            startDecisions()
            return
        }
        query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        send()
    }

    private func startTasks() {
        var loaded = ChatTasks.load(from: store)
        loaded.groups = loaded.noteGroups()
        let lead = loaded.notes.isEmpty ? "Nothing is open." : ""
        messages.append(AIMessage(role: .ai, text: lead, tasks: loaded.notes.isEmpty ? nil : loaded))
        guard !loaded.notes.isEmpty else { return }
        let index = messages.count - 1
        let description = loaded.notes.map { note in
            let lines = note.visible.map { "- \($0.text)" }.joined(separator: "\n")
            return "\(note.title)\n\(lines)"
        }.joined(separator: "\n\n")
        Task { @MainActor in
            var card = loaded
            let summary = await within(25, { await self.engine.overviewTaskGroups(description) })
            let trimmed = summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            card.summary = trimmed.isEmpty ? card.countSummary() : trimmed
            card.settled = true
            guard index < messages.count else { return }
            messages[index].tasks = card
        }
    }

    /// Returns the work's result, or nil when it is still running after `seconds`.
    /// Does not wait for a model call that ignores cancellation.
    private func within(_ seconds: Double, _ work: @escaping @MainActor () async -> String?) async -> String? {
        let gate = ResumeGate()
        return await withCheckedContinuation { continuation in
            let task = Task { @MainActor in
                let value = await work()
                gate.resume(continuation, returning: value)
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                task.cancel()
                gate.resume(continuation, returning: nil)
            }
        }
    }

    private func toggleTask(_ url: URL, _ task: TaskItem) {
        guard let index = messages.lastIndex(where: { $0.tasks != nil }),
              var card = messages[index].tasks,
              let noteIndex = card.notes.firstIndex(where: { $0.url == url }),
              let taskIndex = card.notes[noteIndex].tasks.firstIndex(where: { $0.id == task.id })
        else { return }
        card.notes[noteIndex].tasks[taskIndex].done.toggle()
        messages[index].tasks = card
        PersonalTaskLibrary.shared.setDone(card.notes[noteIndex].tasks[taskIndex].done,
                                           task: card.notes[noteIndex].tasks[taskIndex],
                                           in: url)
        store.saveTasks(url, tasks: card.notes[noteIndex].tasks)
        NotificationCenter.default.post(name: .threadTasksDidChange, object: url)
    }

    private func startDecisions() {
        messages.append(AIMessage(role: .ai, text: "", isThinking: true))
        let index = messages.count - 1
        let notes = recentMeetingNotes()
        Task { @MainActor in
            let answer: String
            if notes.isEmpty {
                answer = "There aren't any recent meetings to read."
            } else {
                answer = await engine.recentDecisions(from: notes)
                    ?? "I couldn't read the recent meetings."
            }
            guard index < messages.count else { return }
            messages[index].isThinking = false
            messages[index].text = answer
        }
    }

    /// Notes from the same latest meetings Home lists, newest first.
    private func recentMeetingNotes() -> String {
        let files = store.groups.flatMap(\.files)
            .filter { !$0.isSeriesDocument }
            .sorted { $0.meetingDate > $1.meetingDate }
            .prefix(5)
        return files.map { file in
            let text = (try? String(contentsOf: file.url, encoding: .utf8)) ?? ""
            let parts = SessionStore.components(of: text)
            var notes = parts.notes.trimmingCharacters(in: .whitespacesAndNewlines)
            if notes.count > 4000 { notes = String(notes.prefix(4000)) }
            var body = notes
            if notes.count < 400 {
                let transcript = parts.transcript.trimmingCharacters(in: .whitespacesAndNewlines)
                if !transcript.isEmpty {
                    body += (body.isEmpty ? "" : "\n\n") + "Transcript:\n" + String(transcript.prefix(2000))
                }
            }
            if body.isEmpty { body = "(no notes)" }
            let when = file.meetingDate.formatted(date: .abbreviated, time: .shortened)
            return "Meeting: \(file.title)\nWhen: \(when)\n\(body)"
        }.joined(separator: "\n\n")
    }

    private func send() {
        let text = trimmed
        guard !text.isEmpty else { return }
        if awaitingPaste {
            awaitingPaste = false
            query = ""
            startReading(text)
            return
        }
        if importReview != nil {
            query = ""
            applyFeedback(text)
            return
        }
        if messages.contains(where: \.isThinking) {
            query = ""
            return
        }
        let scope: AskScope = (hasScope && currentNoteURL != nil)
            ? .currentNote(currentNoteURL!) : .allNotes

        messages.append(AIMessage(role: .you, text: text))
        messages.append(AIMessage(role: .ai, text: "", isThinking: true))
        let aiIndex = messages.count - 1
        query = ""
        focusTick += 1

        streamTask?.cancel()
        let events = engine.ask(text, scope: scope)
        streamTask = Task { @MainActor in
            for await event in events {
                guard aiIndex < messages.count else { break }
                switch event {
                case .sources(let sources):
                    messages[aiIndex].sources = sources
                case .answer(let answer):
                    messages[aiIndex].text = answer
                    messages[aiIndex].isThinking = false
                case .failed(let reason):
                    messages[aiIndex].text = reason
                    messages[aiIndex].isThinking = false
                }
            }
            if aiIndex < messages.count, messages[aiIndex].isThinking {
                messages[aiIndex].isThinking = false
                if messages[aiIndex].text.isEmpty {
                    messages[aiIndex].text = "I couldn't find an answer in your notes."
                }
            }
        }
    }

    private func startReading(_ text: String) {
        let count = text.split(whereSeparator: \.isNewline)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .count
        messages.append(AIMessage(role: .you, text: "Pasted transcript · \(count) lines"))
        messages.append(AIMessage(role: .ai, text: "", isThinking: true))
        let index = messages.count - 1
        let account = NSFullUserName()
        let aliases = UserDefaults.standard.string(forKey: AppSettings.yourNamesKey) ?? ""
        let sample = TranscriptImport.sample(of: text)
        Task { @MainActor in
            let modelText = await engine.completeTranscriptRecipe(sample: sample, accountName: account)
            let review = TranscriptImport.assemble(
                raw: text, accountName: account, aliases: aliases, modelText: modelText)
            #if DEBUG
            NSLog("[import] shape=%@ title=%@ model=%@",
                  String(describing: review.shape),
                  review.title ?? "",
                  modelText ?? "local")
            #endif
            guard index < messages.count else { return }
            messages[index].isThinking = false
            messages[index].text = review.lead
            messages[index].review = review
            importReview = review
            focusTick += 1
        }
    }

    private func applyFeedback(_ text: String) {
        guard let review = importReview else { return }
        messages.append(AIMessage(role: .you, text: text))
        switch review.applying(text) {
        case .confirm:
            commit(review)
        case .updated(let next, let lead):
            showReview(next, lead: lead)
        case .askModel:
            revise(review, instruction: text)
        }
    }

    /// Asks the model for a parser rule, then reads the whole paste again.
    private func revise(_ review: ImportReview, instruction: String) {
        messages.append(AIMessage(role: .ai, text: "", isThinking: true))
        let index = messages.count - 1
        let table = review.rows.map { "\($0.read): \($0.becomes)" }.joined(separator: "\n")
        let examples = review.exampleLines(for: instruction)
        Task { @MainActor in
            let modelText = await engine.reviseTranscriptRules(
                instruction: instruction, table: table, examples: examples)
            var next = review
            var applied = false
            if let modelText, let revision = TranscriptImport.revision(from: modelText) {
                applied = next.apply(revision)
            }
            if !applied {
                let phrases = review.namePhrases(in: instruction)
                if !phrases.isEmpty {
                    applied = next.apply(TranscriptRevision(dropNameContains: phrases))
                }
            }
            #if DEBUG
            NSLog("[import] revise %@", modelText ?? "local")
            #endif
            guard index < messages.count else { return }
            messages[index].isThinking = false
            guard applied else {
                messages[index].text = "I couldn't apply that. Name what to ignore, or who is you."
                return
            }
            for slot in messages.indices where slot != index {
                messages[slot].review = nil
            }
            messages[index].text = next.lead
            messages[index].review = next
            importReview = next
        }
    }

    private func showReview(_ review: ImportReview, lead: String) {
        for index in messages.indices { messages[index].review = nil }
        messages.append(AIMessage(role: .ai, text: lead, review: review))
        importReview = review
    }

    private func commit(_ review: ImportReview) {
        guard let filed = review.commit() else {
            showReview(review, lead: "What should this note be called?")
            return
        }
        if onCommitImport(filed) == nil {
            messages.append(AIMessage(role: .ai, text: "I couldn't import that."))
        }
    }

    private func close() {
        isPresented = false
    }
}

/// Resumes a continuation once. A timeout and a finished model call can both arrive.
private final class ResumeGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resumed = false

    func resume(_ continuation: CheckedContinuation<String?, Never>, returning value: String?) {
        lock.lock()
        let first = !resumed
        resumed = true
        lock.unlock()
        if first { continuation.resume(returning: value) }
    }
}

/// The import reading, in the same plain rows as Home. Confirm sits under the list.
private struct ImportReviewCard: View {
    let review: ImportReview
    let onConfirm: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(review.rows.enumerated()), id: \.element.id) { index, row in
                if index > 0 {
                    Rectangle()
                        .fill(.primary.opacity(0.12))
                        .frame(height: 1)
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(row.read)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(row.becomes)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(row.becomes == "Missing" ? Color.accentColor : .primary)
                        .multilineTextAlignment(.trailing)
                }
                .padding(.vertical, 8)
            }
            Button(action: onConfirm) {
                Text("Confirm")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(review.needsTitle ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.plain)
            .disabled(review.needsTitle)
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Open tasks grouped into larger tasks. Sub-tasks start closed.
private struct OpenTasksCard: View {
    let tasks: ChatTasks
    let onOpenNote: (URL) -> Void
    let onToggle: (URL, TaskItem) -> Void
    @State private var expanded: Set<String> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(tasks.remaining == 0 ? "You're all caught up" : "\(tasks.remaining) open")
                    .font(.system(size: 15, weight: .semibold))
                if !tasks.settled {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Summarizing")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                        ThinkingDots()
                    }
                } else if !tasks.summary.isEmpty {
                    Text(tasks.summary)
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if tasks.settled, tasks.groups.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(tasks.notes) { note in
                        ForEach(note.visible) { task in
                            subtask(ChatTaskRef(noteURL: note.url, noteTitle: note.title, taskID: task.id), task)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(tasks.groups.enumerated()), id: \.element.id) { index, group in
                        if index > 0 {
                            Rectangle()
                                .fill(.primary.opacity(0.12))
                                .frame(height: 1)
                        }
                        groupBlock(group)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func groupBlock(_ group: ChatTaskGroup) -> some View {
        let open = expanded.contains(group.id)
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if open { expanded.remove(group.id) } else { expanded.insert(group.id) }
                }
            } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                    VStack(alignment: .leading, spacing: 1) {
                        Text(group.title)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.primary)
                            .multilineTextAlignment(.leading)
                        if !group.owner.isEmpty {
                            Text(group.owner)
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 8)
                    Text("\(tasks.remaining(in: group))")
                        .font(.system(size: 12))
                        .foregroundStyle(.tertiary)
                        .monospacedDigit()
                }
                .contentShape(Rectangle())
                .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            if open {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(group.refs) { ref in
                        if let task = tasks.task(for: ref) {
                            subtask(ref, task, showsNote: false)
                        }
                    }
                }
                .padding(.leading, 18)
                .padding(.bottom, 6)
            }
        }
    }

    private func subtask(_ ref: ChatTaskRef, _ task: TaskItem, showsNote: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Button { onToggle(ref.noteURL, task) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(task.done ? Color.accentColor : Color.secondary)
                    Text(task.text)
                        .font(.system(size: 13))
                        .strikethrough(task.done, color: .secondary)
                        .foregroundStyle(task.done ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if showsNote {
                Spacer(minLength: 8)
                Button { onOpenNote(ref.noteURL) } label: {
                    Text(ref.noteTitle)
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

/// Multiline paste. Return keeps a line break. Command-Return sends.
private struct ImportPasteBox: NSViewRepresentable {
    @Binding var text: String
    var focusTick: Int
    var onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = ImportScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        let view = ImportTextView()
        view.isEditable = true
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.font = .systemFont(ofSize: NSFont.systemFontSize)
        view.textContainerInset = NSSize(width: 0, height: 1)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.delegate = context.coordinator
        view.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmit()
        }
        scroll.documentView = view
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? ImportTextView else { return }
        view.onSubmit = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onSubmit()
        }
        if view.string != text { view.string = text }
        let width = scroll.contentSize.width
        if width > 1, abs(view.frame.width - width) > 1 {
            view.frame.size.width = width
        }
        if context.coordinator.lastFocusTick != focusTick {
            context.coordinator.lastFocusTick = focusTick
            DispatchQueue.main.async { view.window?.makeFirstResponder(view) }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ImportPasteBox
        var lastFocusTick = -1
        init(_ parent: ImportPasteBox) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
            view.needsDisplay = true
        }
    }
}

private final class ImportScrollView: NSScrollView {
    override func layout() {
        super.layout()
        guard let view = documentView else { return }
        let width = contentSize.width
        guard width > 1, abs(view.frame.width - width) > 1 else { return }
        view.frame.size.width = width
    }
}

private final class ImportTextView: NSTextView {
    var onSubmit: () -> Void = {}
    private let placeholder = "Paste a transcript"

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty else { return }
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: NSFont.systemFontSize),
            .foregroundColor: NSColor.placeholderTextColor
        ]
        placeholder.draw(at: NSPoint(x: textContainerInset.width + 2, y: textContainerInset.height),
                         withAttributes: attrs)
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 36, event.modifierFlags.contains(.command) {
            onSubmit()
            return
        }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true
    }
}

/// The central Tasks surface: every note's action items in one place, grouped
/// by folder → note. Toggling a box persists back to that note's file (and
/// notifies any open editor); tapping a task jumps to its note.
private struct AllTasksView: View {
    @ObservedObject var store: SessionStore
    /// Driven by the toolbar's All | Open switcher (Open == hide completed).
    let hideCompleted: Bool
    let onOpenNote: (URL) -> Void

    /// One note's tasks, keyed by its file URL.
    private struct NoteTasks: Identifiable {
        let url: URL
        let title: String
        var tasks: [TaskItem]
        var id: URL { url }
    }
    /// One library folder and the notes under it that have tasks.
    private struct FolderTasks: Identifiable {
        let folderURL: URL
        let name: String
        var notes: [NoteTasks]
        var id: URL { folderURL }
    }

    @State private var folders: [FolderTasks] = []

    private var totalRemaining: Int {
        folders.reduce(0) { sum, folder in
            sum + folder.notes.reduce(0) { $0 + $1.tasks.filter { !$0.done }.count }
        }
    }

    /// Notes to display after applying the hide-completed filter. A note with
    /// only completed tasks disappears entirely when completed are hidden.
    private func visibleNotes(_ folder: FolderTasks) -> [NoteTasks] {
        guard hideCompleted else { return folder.notes }
        return folder.notes.compactMap { note in
            let open = note.tasks.filter { !$0.done }
            return open.isEmpty ? nil : NoteTasks(url: note.url, title: note.title, tasks: open)
        }
    }

    private func visibleFolders() -> [FolderTasks] {
        folders.compactMap { folder in
            let notes = visibleNotes(folder)
            return notes.isEmpty ? nil : FolderTasks(folderURL: folder.folderURL,
                                                     name: folder.name, notes: notes)
        }
    }

    /// Renders inline Markdown (e.g. `**bold**`) in a task's text.
    private static func rendered(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                header
                let shown = visibleFolders()
                if shown.isEmpty {
                    emptyState
                } else {
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, folder in
                        folderSection(folder)
                        if index < shown.count - 1 {
                            Rectangle()
                                .fill(.primary.opacity(0.12))
                                .frame(height: 1)
                                .padding(.top, 8)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .onAppear(perform: rebuild)
        .onReceive(store.$groups) { _ in rebuild() }
        .onReceive(NotificationCenter.default.publisher(for: .threadTasksDidChange)) { _ in
            rebuild()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Tasks")
                .font(.system(size: 22, weight: .bold))
            Text(totalRemaining == 0
                 ? "You're all caught up"
                 : "\(totalRemaining) open across your notes")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "checklist")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(.tertiary)
            Text(hideCompleted ? "No open tasks" : "No tasks yet")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(hideCompleted
                 ? "Everything with a task is complete."
                 : "Tasks you add in a note — or that Enhance extracts — show up here.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, 48)
    }

    private func folderSection(_ folder: FolderTasks) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if !store.isInbox(folder.folderURL) {
                Text(folder.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .textCase(.uppercase)
                    .padding(.bottom, 4)
            }
            ForEach(folder.notes) { note in
                noteRow(note)
            }
        }
    }

    private func noteRow(_ note: NoteTasks) -> some View {
        let remaining = note.tasks.filter { !$0.done }.count
        return VStack(alignment: .leading, spacing: 8) {
            Button { onOpenNote(note.url) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "doc.text")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text(note.title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.tertiary)
                    Spacer()
                    Text("\(remaining) left")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open note")

            ForEach(note.tasks) { task in
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Button { toggle(note.url, task) } label: {
                        HStack(alignment: .firstTextBaseline, spacing: 9) {
                            Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15))
                                .foregroundStyle(task.done ? Color.accentColor : Color.secondary)
                            Text(Self.rendered(task.text))
                                .font(.body)
                                .strikethrough(task.done, color: .secondary)
                                .foregroundStyle(task.done ? .secondary : .primary)
                                .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    PersonalTaskInfoButton(note: note.url, task: task)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 12)
    }

    /// Reads every note's tasks fresh, keeping only notes that have at least one.
    private func rebuild() {
        folders = store.groups.compactMap { group in
            let notes = group.files.compactMap { file -> NoteTasks? in
                let tasks = store.loadTasks(file.url)
                guard !tasks.isEmpty else { return nil }
                return NoteTasks(url: file.url, title: file.title, tasks: tasks)
            }
            return notes.isEmpty ? nil : FolderTasks(folderURL: group.folderURL,
                                                     name: group.name, notes: notes)
        }
    }

    /// Flips a task's done-state and writes the note's full list back to disk,
    /// then notifies any open editor for that note to reload its strip.
    private func toggle(_ url: URL, _ task: TaskItem) {
        guard let fi = folders.firstIndex(where: { $0.notes.contains { $0.url == url } }),
              let ni = folders[fi].notes.firstIndex(where: { $0.url == url }),
              let ti = folders[fi].notes[ni].tasks.firstIndex(where: { $0.id == task.id })
        else { return }
        folders[fi].notes[ni].tasks[ti].done.toggle()
        PersonalTaskLibrary.shared.setDone(folders[fi].notes[ni].tasks[ti].done,
                                           task: folders[fi].notes[ni].tasks[ti],
                                           in: url)
        store.saveTasks(url, tasks: folders[fi].notes[ni].tasks)
        NotificationCenter.default.post(name: .threadTasksDidChange, object: url)
    }
}

/// Recent dictation lines. Rows match the Tasks page, with Copy on each one.
private struct DictationList: View {
    @ObservedObject private var history = DictationHistory.shared
    @AppStorage(AppSettings.dictationKeepKey) private var keep = 5
    @State private var copiedID: UUID?

    private var keepCount: Int { DictationHistory.steps.contains(keep) ? keep : 5 }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Dictations")
                        .font(.system(size: 22, weight: .bold))
                    Text(history.items.isEmpty
                         ? "Lines from the shortcut show up here"
                         : "The last \(history.items.count) from the shortcut")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if history.items.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "mic")
                            .font(.system(size: 28, weight: .regular))
                            .foregroundStyle(.tertiary)
                        Text("No dictations yet")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("A finished shortcut line is kept here. The oldest drops off after \(keepCount).")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 48)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(history.items) { item in
                            HStack(alignment: .firstTextBaseline, spacing: 9) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.text)
                                        .font(.body)
                                        .foregroundStyle(.primary)
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Text(item.createdAt.formatted(date: .abbreviated, time: .shortened))
                                        .font(.system(size: 11))
                                        .foregroundStyle(.tertiary)
                                }
                                Button { copy(item) } label: {
                                    Image(systemName: copiedID == item.id ? "checkmark" : "doc.on.doc")
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16, height: 16)
                                }
                                .buttonStyle(.plain)
                                .help("Copy")
                                .accessibilityLabel("Copy dictation")
                                Button { history.remove(item.id) } label: {
                                    Image(systemName: "xmark")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 16, height: 16)
                                }
                                .buttonStyle(.plain)
                                .help("Remove")
                                .accessibilityLabel("Remove dictation")
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 16)
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func copy(_ item: DictationHistory.Item) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(item.text, forType: .string)
        copiedID = item.id
        Task {
            try? await Task.sleep(for: .seconds(1.2))
            if copiedID == item.id { copiedID = nil }
        }
    }
}

/// Renders an AI answer's lightweight Markdown — paragraphs, bullet and
/// numbered lists, inline bold/italic — in blue, with `[n]` citation markers
/// shown as small raised superscripts.
private struct AnswerText: View {
    let text: String
    /// Accent blue on the panel's card; the note's own chat overrides it, since it
    /// renders straight onto a blurred note where thin blue text doesn't hold up.
    var tint: Color = .blue
    var bold = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Self.parse(text)) { block in
                switch block.kind {
                case .heading:
                    Text(block.content).font(.headline)
                case .paragraph:
                    Text(block.content).font(.body)
                case .bullet:
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("•")
                        Text(block.content)
                        Spacer(minLength: 0)
                    }
                    .font(.body)
                case .numbered(let n):
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("\(n).")
                        Text(block.content)
                        Spacer(minLength: 0)
                    }
                    .font(.body)
                }
            }
        }
        .foregroundStyle(tint)
        .fontWeight(bold ? .bold : nil)
        .multilineTextAlignment(.leading)
    }

    private struct Block: Identifiable {
        enum Kind: Equatable { case heading, paragraph, bullet, numbered(Int) }
        let id: Int
        let kind: Kind
        let content: AttributedString
    }

    private static func parse(_ text: String) -> [Block] {
        var blocks: [Block] = []
        var idx = 0
        for raw in text.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }
            defer { idx += 1 }

            if line.hasPrefix("#") {
                let t = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                blocks.append(Block(id: idx, kind: .heading, content: inline(t)))
                continue
            }
            // Numbered lists accept either a period or closing parenthesis marker.
            // Require a space/end after the mark
            // so decimals like "3.5" aren't mistaken for a list).
            if let dot = line.firstIndex(where: { $0 == "." || $0 == ")" }),
               dot != line.startIndex,
               line[line.startIndex..<dot].allSatisfy(\.isNumber),
               let n = Int(line[line.startIndex..<dot]) {
                let after = line.index(after: dot)
                if after == line.endIndex || line[after] == " " {
                    let rest = line[after...].trimmingCharacters(in: .whitespaces)
                    blocks.append(Block(id: idx, kind: .numbered(n), content: inline(rest)))
                    continue
                }
            }
            if let first = line.first, "-*•".contains(first) {
                let rest = line.dropFirst().trimmingCharacters(in: .whitespaces)
                blocks.append(Block(id: idx, kind: .bullet, content: inline(rest)))
                continue
            }
            blocks.append(Block(id: idx, kind: .paragraph, content: inline(line)))
        }
        return blocks
    }

    /// Parses inline Markdown (bold/italic) and raises `[n]` citations.
    private static func inline(_ s: String) -> AttributedString {
        var attr = (try? AttributedString(
            markdown: s,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(s)
        let rendered = String(attr.characters)
        if let regex = try? NSRegularExpression(pattern: "\\[\\d+\\]") {
            let ns = rendered as NSString
            for match in regex.matches(in: rendered, range: NSRange(location: 0, length: ns.length)) {
                let start = attr.index(attr.startIndex, offsetByCharacters: match.range.location)
                let end = attr.index(start, offsetByCharacters: match.range.length)
                attr[start..<end].font = .system(size: 9, weight: .bold)
                attr[start..<end].baselineOffset = 5
            }
        }
        return attr
    }
}

/// A simple wrapping layout (left-to-right, wrapping to new rows) for the
/// citation source chips.
private struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0; y += rowHeight + spacing; rowHeight = 0
            }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: maxWidth == .infinity ? x : maxWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX; y += rowHeight + spacing; rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// Three dots that fill in sequence and loop — the Ask "thinking" indicator.
private struct ThinkingDots: View {
    /// Matches whatever the answer it precedes will be drawn in.
    var tint: Color = Color(nsColor: .systemBlue)
    @State private var phase = 0
    private let timer = Timer.publish(every: 0.35, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { i in
                Circle()
                    .fill(tint)
                    // Filled once the sweep reaches this dot; empties on wrap.
                    .opacity(i <= phase ? 1 : 0.18)
                    .frame(width: 7, height: 7)
                    .animation(.easeInOut(duration: 0.25), value: phase)
            }
        }
        .frame(height: 18)
        .onReceive(timer) { _ in
            // 0,1,2 fill one by one, then a blank beat before repeating.
            phase = phase >= 3 ? 0 : phase + 1
        }
    }
}

/// AppKit-backed single-line field: reliably reports Return (submit) and
/// backspace-on-empty (which SwiftUI's TextField swallows), and refocuses when
/// `focusTick` changes.
/// A switch for the Setup cards whose off state stays a clearly visible gray.
/// The system `.switch` draws its off track nearly white, which washed out over
/// the translucent glass cards in light mode; this draws its own track so both
/// states read at a glance in either appearance.
struct SetupToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        let on = configuration.isOn
        return Capsule()
            .fill(on ? Color.accentColor : Color(nsColor: .systemGray).opacity(0.6))
            .frame(width: 38, height: 22)
            .overlay(alignment: on ? .trailing : .leading) {
                Circle()
                    .fill(.white)
                    .shadow(color: .black.opacity(0.2), radius: 0.5, y: 0.5)
                    .padding(2)
            }
            .overlay { Capsule().strokeBorder(.black.opacity(0.08), lineWidth: 0.5) }
            .contentShape(Capsule())
            .onTapGesture {
                withAnimation(.easeInOut(duration: 0.18)) { configuration.isOn.toggle() }
            }
            .accessibilityRepresentation {
                Toggle(isOn: configuration.$isOn) { configuration.label }
            }
    }
}

/// Reports focus from the click itself. NSTextField's editing callbacks wait
/// until the first character, so a click never showed the suggestion pills.
private final class FocusTextField: NSTextField {
    var onFocus: () -> Void = {}
    var onBlur: () -> Void = {}

    override func mouseDown(with event: NSEvent) {
        super.mouseDown(with: event)
        onFocus()
    }

    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onBlur()
    }
}

private struct AIInputField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focusTick: Int
    var onSubmit: () -> Void
    var onBackspaceEmpty: () -> Void
    var onFocus: () -> Void = {}
    var onBlur: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = FocusTextField(string: text)
        field.placeholderString = placeholder
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.usesSingleLineMode = true
        field.cell?.wraps = false
        field.cell?.isScrollable = true
        field.lineBreakMode = .byTruncatingTail
        field.delegate = context.coordinator
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.onFocus = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onFocus()
        }
        field.onBlur = { [weak coordinator = context.coordinator] in
            coordinator?.parent.onBlur()
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text { nsView.stringValue = text }
        nsView.placeholderString = placeholder
        if context.coordinator.lastFocusTick != focusTick {
            context.coordinator.lastFocusTick = focusTick
            DispatchQueue.main.async { nsView.window?.makeFirstResponder(nsView) }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AIInputField
        var lastFocusTick = -1
        init(_ parent: AIInputField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func controlTextDidBeginEditing(_ obj: Notification) {
            parent.onFocus()
        }

        func controlTextDidEndEditing(_ obj: Notification) {
            parent.onBlur()
        }

        func control(_ control: NSControl, textView: NSTextView,
                     doCommandBy commandSelector: Selector) -> Bool {
            switch commandSelector {
            case #selector(NSResponder.insertNewline(_:)):
                parent.onSubmit()
                return true
            case #selector(NSResponder.deleteBackward(_:)):
                if control.stringValue.isEmpty {
                    parent.onBackspaceEmpty()
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}

/// Spinner to the right of a pill's status word. Same size on Summarizing and Slack.
private struct PillSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(width: 14, height: 14)
    }
}

/// Which template Enhance will use and the button that runs it, as one capsule under
/// the note's title: the name reads as a caption on the note it belongs to, and the
/// action sits at the end of the sentence it describes.
///
/// Was a toolbar item, where the name had to be capped hard enough to keep the whole
/// trailing run out of the window's >> overflow menu. Here it only has to share a
/// line with the title.
/// Outline capsule shared by the date, summary, Slack, and tasks chips.
private struct OutlineChip: ViewModifier {
    static let height: CGFloat = 30

    func body(content: Content) -> some View {
        content
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: Self.height)
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.16), lineWidth: 1)
            }
    }
}

private struct EnhanceBar: View {
    @ObservedObject var templates: EnhanceTemplateStore
    /// Empty selects Thread's built-in Default; otherwise a template's UUID string.
    @Binding var selectedID: String
    /// Display name for `selectedID`, resolved by the parent (which needs it for the
    /// Setup row too).
    var name: String
    var isEnhancing: Bool
    var isAvailable: Bool
    var unavailableReason: String?
    var onEnhance: () -> Void = {}
    var onOpenTemplates: (Bool) -> Void = { _ in }

    @State private var hoveringName = false
    @State private var hoveringRun = false
    @Environment(\.colorScheme) private var scheme

    private var canEnhance: Bool { !isEnhancing && isAvailable }

    /// Full white on hover, a shade back at rest, and dimmed when there is nothing
    /// to run — the disc carries the button's state now that it has no glyph colour.
    private var discOpacity: Double {
        guard canEnhance else { return 0.4 }
        return hoveringRun ? 1 : 0.88
    }

    var body: some View {
        // Enough of a gap that a faded name reads as running out of room rather than
        // as sliding under the button.
        HStack(spacing: 8) {
            cappedTemplateMenu
            if !isEnhancing {
                runButton
            }
        }
        .modifier(OutlineChip())
    }

    /// The cap sits out here, around the menu, because a `Menu` lays its label out
    /// itself and discards a width applied inside it.
    @ViewBuilder private var cappedTemplateMenu: some View {
        if Self.nameWidth(name) + Self.labelChrome > Self.labelCap {
            templateMenu
                // Let the menu lay out at its full width first, then clip the box
                // around it. Constrained directly it ellipsises its own label, and
                // the fade never gets anything to act on.
                .fixedSize()
                .frame(width: Self.labelCap, alignment: .leading)
                .clipped()
                // Fade rather than ellipsise: an ellipsis reads as a clipped button
                // title, the fade as a name that runs on.
                .mask {
                    LinearGradient(
                        stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black,
                                  location: (Self.labelCap - 30) / Self.labelCap),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing)
                }
        } else {
            templateMenu
        }
    }

    private var templateMenu: some View {
        Menu {
            Picker("Template", selection: $selectedID) {
                ForEach(templates.templates) { template in
                    Text(template.name.isEmpty ? "Untitled Template" : template.name)
                        .tag(template.id.uuidString)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Divider()
            Button { onOpenTemplates(true) } label: {
                Label("New", systemImage: "plus")
            }
            Button { onOpenTemplates(false) } label: {
                Label("Edit", systemImage: "pencil")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "list.bullet.rectangle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(isEnhancing ? "Summarizing" : name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                if isEnhancing {
                    PillSpinner()
                }
            }
            .padding(.horizontal, 2)
            .background {
                if hoveringName { Capsule().fill(Color.primary.opacity(0.08)) }
            }
            .contentShape(Capsule())
        }
        // The name itself is the control; a chevron beside it would read as a
        // separate button inside the capsule.
        .menuIndicator(.hidden)
        // Left native, a menu draws its own dark hover slab, which reads as a black
        // box on the note.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .controlSize(.small)
        .onHover { hoveringName = $0 }
        .disabled(isEnhancing)
        .accessibilityLabel(isEnhancing ? "Summarizing" : "Enhance template")
        .help(isEnhancing ? "Summarizing" : "Enhance template: \(name)")
    }

    /// Runs the enhance, circular and at the capsule's trailing end: the name says
    /// what will happen, this starts it.
    private var runButton: some View {
        Button(action: onEnhance) {
            ZStack {
                if isEnhancing {
                    ProgressView().controlSize(.small)
                } else if scheme == .light {
                    // A white disc has nothing to stand out from on a light capsule,
                    // so here the glyph carries the button: accent blue, over a tint
                    // that appears on hover.
                    if hoveringRun && canEnhance {
                        Circle().fill(Color.accentColor.opacity(0.15))
                    }
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Color.accentColor.opacity(canEnhance ? 1 : 0.4))
                } else {
                    // The disc is the glyph: sparkles knocked out of it, so the
                    // capsule's own dark fill reads through the cut.
                    Circle()
                        .fill(.white.opacity(discOpacity))
                        .overlay {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .semibold))
                                .blendMode(.destinationOut)
                        }
                        // The knockout is scoped to this group; without it the cut
                        // punches through the note behind the capsule as well.
                        .compositingGroup()
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hoveringRun = $0 }
        .disabled(!canEnhance)
        .accessibilityLabel("Enhance notes")
        .accessibilityValue(isEnhancing ? "In progress" : "\(name) template")
        .help(isAvailable
              ? "Enhance notes with \(name)"
              : (unavailableReason ?? "AI is unavailable"))
    }

    /// Names are user-authored and unbounded; past this the label fades out.
    private static let labelCap: CGFloat = 260

    /// The glyph, its spacing, and the label's own horizontal insets.
    private static let labelChrome: CGFloat = 32

    private static func nameWidth(_ name: String) -> CGFloat {
        let font = NSFont.systemFont(ofSize: 13)
        return ceil((name as NSString).size(withAttributes: [.font: font]).width) + 1
    }
}

/// Glass disc for the compact-window globe. The toolbar globe stays a plain glyph.
private struct LanguageButtonChrome: ViewModifier {
    var glass: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if glass {
            content.glassEffect(AppAppearance.glass(interactive: true), in: .circle)
        } else {
            content
        }
    }
}

/// Translate icon beside the transcript button. Picks up to three extra languages for this note.
private struct NoteLanguageButton: View {
    let selected: [String]
    let choices: [NoteLanguages.Choice]
    var glass: Bool = false
    let onChange: ([String]) -> Void
    @Environment(\.colorScheme) private var scheme
    @AppStorage(MeetingLanguageSetting.key) private var meetingLanguage = ""
    @State private var open = false

    private var defaultID: String {
        let raw = meetingLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        let locale = raw.isEmpty ? Locale.current : Locale(identifier: raw)
        return locale.identifier(.bcp47)
    }

    private var chosen: [String] {
        selected.filter { $0 != defaultID }
    }

    private var rows: [NoteLanguages.Choice] {
        choices.filter { $0.id != defaultID }
    }

    private var defaultLabel: String {
        SpeechLocaleResolver.label(for: defaultID)
    }

    var body: some View {
        Button {
            open.toggle()
        } label: {
            Image(systemName: "translate")
                .font(.system(size: glass ? 14 : 15, weight: .medium))
                .foregroundStyle(glyph)
                .frame(width: glass ? 26 : 18, height: 26)
                .background {
                    if glass {
                        if !chosen.isEmpty {
                            Circle().fill(.white.opacity(0.75))
                        } else if AppAppearance.liquidGlass {
                            Circle().fill(Color(nsColor: .windowBackgroundColor).opacity(0.6))
                        }
                    }
                }
        }
        .buttonStyle(.plain)
        .modifier(LanguageButtonChrome(glass: glass))
        .help(chosen.isEmpty ? "Additional languages" : "Additional languages, \(chosen.count) of \(NoteLanguages.maxCount)")
        .accessibilityLabel("Additional languages")
        .accessibilityValue(chosen.isEmpty ? "None" : "\(chosen.count) selected")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            languageList
        }
    }

    private var glyph: AnyShapeStyle {
        if !chosen.isEmpty { return AnyShapeStyle(Color.accentColor) }
        if glass { return AnyShapeStyle(scheme == .dark ? Color.white : Color(white: 0.25)) }
        return AnyShapeStyle(.primary)
    }

    private var languageList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Additional languages")
                .font(.system(size: 13, weight: .semibold))
            Text("On top of \(defaultLabel).")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if rows.isEmpty {
                Text("Loading languages…")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { choice in
                            languageRow(choice)
                        }
                    }
                }
                .frame(maxHeight: 320)
            }
        }
        .padding(12)
        .frame(width: 280)
    }

    private func languageRow(_ choice: NoteLanguages.Choice) -> some View {
        let on = chosen.contains(choice.id)
        let blocked = !on && chosen.count >= NoteLanguages.maxCount
        return Button {
            toggle(choice.id)
        } label: {
            HStack(spacing: 8) {
                Text(choice.label)
                    .font(.system(size: 13))
                    .foregroundStyle(blocked ? .tertiary : .primary)
                if choice.dictation {
                    Text("dictation")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                }
                Spacer(minLength: 8)
                if on {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(blocked)
        .accessibilityLabel(choice.label)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func toggle(_ id: String) {
        var next = chosen
        if let index = next.firstIndex(of: id) {
            next.remove(at: index)
        } else if next.count < NoteLanguages.maxCount {
            next.append(id)
        }
        onChange(next)
    }
}

/// Start/Stop toolbar button. While recording it shows an animated red waveform
/// (instead of a static stop glyph); idle it shows the mic-waveform to start.
private struct RecordButton: View {
    @ObservedObject var capture: AudioCaptureController
    let onStart: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button {
            if capture.isActive { capture.stop() } else { onStart() }
        } label: {
            Group {
                if capture.isActive {
                    Image(systemName: "waveform")
                        .symbolEffect(.variableColor.iterative, options: .repeating)
                        .foregroundStyle(.red)
                } else {
                    Image(systemName: "waveform.badge.mic")
                        .foregroundStyle(Color.accentColor)
                }
            }
            // Matches the compact window's discs, and leaves the waveform clear of the
            // edge — at 24 the glyph ran right up against it.
            .frame(width: 26, height: 26)
            // Dark mode only, and the same pale disc the compact window already puts
            // under this button: a coloured glyph on a dark toolbar is thin, and it's
            // the one control here that should read as primary. In light mode the
            // toolbar is already pale, so a white disc would only blur its edges.
            .background {
                if scheme == .dark { Circle().fill(.white.opacity(0.75)) }
            }
        }
        .buttonStyle(.plain)
        .help(capture.isActive ? "Stop transcribing" : "Start transcribing")
        .accessibilityLabel(capture.isActive ? "Stop" : "Transcribe")
    }
}

private struct TranscriptView: View {
    @ObservedObject var lines: LiveLines
    /// Room at the foot for the floating ask field, so the newest line can still be
    /// scrolled clear of it.
    var bottomInset: CGFloat = 0
    @State private var lastDraftFollow = Date.distantPast
    @AppStorage(AppSettings.transcriptFinalOnlyKey) private var finalLinesOnly = false

    // Committed (finalized) lines. Only changes when a result finalizes, so the
    // heavy grouped view below is rebuilt rarely — not on every draft token.
    private var committedItems: [TranscriptItem] {
        // Order by when each turn's audio *started*, not when it finalized: the
        // mic ("You") and system-audio ("Meeting") recognizers finalize
        // independently, so finalize-order can differ from spoken order.
        lines.entries
            .sorted { $0.startedAt < $1.startedAt }
            .map {
                TranscriptItem(id: $0.id.uuidString, speaker: $0.speaker, text: $0.text,
                               isLive: false, speakerName: $0.speakerName, at: $0.startedAt)
            }
    }

    // Live words, plus one Listening or Translating line per stretch still being decided.
    private var liveItems: [TranscriptItem] {
        if finalLinesOnly { return [] }
        var result: [TranscriptItem] = []
        if !lines.youVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-you", speaker: .you, text: lines.youVolatile,
                                         isLive: true, speakerName: lines.localUserName))
        }
        if !lines.meetingVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-meeting", speaker: .meeting, text: lines.meetingVolatile,
                                         isLive: true, speakerName: lines.meetingVolatileSpeaker))
        }
        if !lines.youPeerVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-you-peer", speaker: .you, text: lines.youPeerVolatile,
                                         isLive: true, speakerName: lines.youPeerName))
        }
        if !lines.meetingPeerVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-meeting-peer", speaker: .meeting, text: lines.meetingPeerVolatile,
                                         isLive: true, speakerName: lines.meetingPeerName))
        }
        result.append(contentsOf: phaseItems(lines.youPhases, speaker: .you))
        result.append(contentsOf: phaseItems(lines.meetingPhases, speaker: .meeting))
        return result
    }

    private var orderedItems: [TranscriptItem] {
        (committedItems + liveItems).sorted { $0.at < $1.at }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Group {
                    if committedItems.isEmpty && liveItems.isEmpty {
                        EmptyState()
                            .padding(.top, 60)
                    } else {
                        VStack(spacing: 14) {
                            GroupedTranscript(items: orderedItems)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(20)
            }
            .scrollContentBackground(.hidden)
            .contentMargins(.bottom, bottomInset, for: .scrollContent)
            // A new bubble always follows. The draft follows too, but not on
            // every token — that scroll was rebuilding the view each word.
            .onChange(of: lines.entries.count) { _, _ in
                scrollToBottom(proxy, animated: true)
            }
            .onChange(of: lines.youVolatile) { _, _ in followDraft(proxy) }
            .onChange(of: lines.meetingVolatile) { _, _ in followDraft(proxy) }
            .onChange(of: lines.youPeerVolatile) { _, _ in followDraft(proxy) }
            .onChange(of: lines.meetingPeerVolatile) { _, _ in followDraft(proxy) }
            .onChange(of: lines.youPhases) { _, _ in followDraft(proxy) }
            .onChange(of: lines.meetingPhases) { _, _ in followDraft(proxy) }
        }
        .background(TranscriptRenderProbe(revision: lines.transcriptRevision))
    }

    private func followDraft(_ proxy: ScrollViewProxy) {
        let now = Date()
        guard now.timeIntervalSince(lastDraftFollow) > 0.4 else { return }
        lastDraftFollow = now
        scrollToBottom(proxy, animated: false)
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo("bottom", anchor: .bottom)
            }
        } else {
            proxy.scrollTo("bottom", anchor: .bottom)
        }
    }
}

private struct TranscriptRenderProbe: NSViewRepresentable {
    let revision: Int

    func makeNSView(context: Context) -> NSView {
        NSView(frame: .zero)
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        TranscriptionDiagnostics.shared.recordRendered(revision: revision)
    }
}

// MARK: - Glossary panel

enum GlossaryPanelMode {
    /// Post-enhance inbox of proposed corrections to accept or dismiss.
    case suggestions
    /// The full list of learned terms, each removable.
    case allTerms
}

/// Right-docked glass panel. In `.suggestions` mode it shows mis-heard proper
/// nouns turned up by an enhance (accept teaches the glossary + fixes the note);
/// in `.allTerms` mode it lists every saved term with a delete action.
private struct GlossaryPanel: View {
    var mode: GlossaryPanelMode = .suggestions
    @Binding var candidates: [GlossaryCandidate]
    @ObservedObject var glossary: Glossary
    /// The note in view — accepted corrections are applied to it in place.
    var currentNoteURL: URL?
    var onClose: () -> Void = {}
    @State private var expandedCandidateIDs: Set<UUID> = []

    static let width: CGFloat = DetailPanel.columnWidth

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            switch mode {
            case .suggestions: suggestionsBody
            case .allTerms: allTermsBody
            }
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        // Content insets only; the surface behind all of this belongs to
        // `dockedColumn`, which has to reach further up than the content may.
        .padding(.vertical, DetailPanel.top)
        .padding(.trailing, DetailPanel.trailing)
        .onExitCommand(perform: onClose)
        .onChange(of: candidates) { _, updated in
            expandedCandidateIDs.formIntersection(Set(updated.map(\.id)))
        }
    }

    // MARK: Suggestions mode

    private var suggestionsBody: some View {
        VStack(spacing: 0) {
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(candidates) { row($0) }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            if candidates.count > 1 {
                Divider().opacity(0.35)
                Button(action: acceptAll) {
                    Text("Add all")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.accentColor)
            }
        }
    }

    // MARK: All-terms mode

    private var allTermsBody: some View {
        Group {
            if glossary.terms.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "textformat.abc")
                        .font(.system(size: 22))
                        .foregroundStyle(.tertiary)
                    Text("No terms yet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                    Text("Corrections you accept will show up here.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
            } else {
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(glossary.terms.sorted { $0.canonical.localizedCaseInsensitiveCompare($1.canonical) == .orderedAscending }) { termRow($0) }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
            }
        }
    }

    private func termRow(_ term: GlossaryTerm) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(term.canonical)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                if !term.variants.isEmpty {
                    Text("also heard: " + term.variants.joined(separator: ", "))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 4)
            Button { glossary.remove(term) } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete \(term.canonical)")
            .help("Delete term")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Glossary")
                    .font(.system(size: 13, weight: .semibold))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    private var subtitle: LocalizedStringKey {
        switch mode {
        case .suggestions: return "^[\(candidates.count) suggestion](inflect: true)"
        case .allTerms: return "^[\(glossary.terms.count) term](inflect: true)"
        }
    }

    private func row(_ c: GlossaryCandidate) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    guard !c.contexts.isEmpty else { return }
                    withAnimation(.easeInOut(duration: 0.18)) {
                        if expandedCandidateIDs.contains(c.id) {
                            expandedCandidateIDs.remove(c.id)
                        } else {
                            expandedCandidateIDs.insert(c.id)
                        }
                    }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(c.variant)
                                .foregroundStyle(.secondary)
                                .strikethrough(true, color: .secondary.opacity(0.6))
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(c.canonical)
                                .fontWeight(.semibold)
                        }
                        .font(.system(size: 12))
                        .lineLimit(1)
                        if !c.contexts.isEmpty {
                            HStack(spacing: 4) {
                                Text(c.count == 1 ? "heard once" : "heard \(c.count)×")
                                Image(systemName: expandedCandidateIDs.contains(c.id)
                                      ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                            }
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        }
                    }
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
                .accessibilityLabel("\(c.variant), suggested correction \(c.canonical), heard \(c.count) times")
                .accessibilityHint(c.contexts.isEmpty ? "" : "Shows the sentences where it was heard")

                Button { dismiss(c) } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .help("Dismiss for this note")
                .accessibilityLabel("Dismiss for this note")
                Button { accept(c) } label: {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .glassEffect(AppAppearance.glass(interactive: true), in: .circle)
                .help("Add to glossary")
                .accessibilityLabel("Add \(c.canonical) to glossary")
            }

            if expandedCandidateIDs.contains(c.id), !c.contexts.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(c.contexts.enumerated()), id: \.offset) { _, context in
                        Text(highlightedContext(context, term: c.variant))
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
    }

    private func highlightedContext(_ context: String, term: String) -> AttributedString {
        let result = NSMutableAttributedString(string: context)
        let pattern = Glossary.matchingPattern(for: term)
        if let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) {
            let fullRange = NSRange(location: 0, length: (context as NSString).length)
            for match in regex.matches(in: context, range: fullRange) {
                result.addAttribute(
                    .font,
                    value: NSFont.boldSystemFont(ofSize: 10),
                    range: match.range
                )
            }
        }
        return AttributedString(result)
    }

    private func accept(_ c: GlossaryCandidate) {
        glossary.accept(c)
        applyInPlace(c)
        remove(c)
    }

    private func dismiss(_ c: GlossaryCandidate) {
        if let currentNoteURL {
            glossary.dismiss(c, for: currentNoteURL)
        }
        remove(c)
    }

    private func acceptAll() {
        for c in candidates {
            glossary.accept(c)
            applyInPlace(c)
        }
        onClose()
    }

    /// Corrects the currently-open note's text immediately so accepting a
    /// suggestion visibly fixes the note (not just future enhances).
    private func applyInPlace(_ c: GlossaryCandidate) {
        guard let url = currentNoteURL else { return }
        NotificationCenter.default.post(
            name: .threadApplyCorrection,
            object: CorrectionRequest(url: url, variant: c.variant, canonical: c.canonical))
    }

    private func remove(_ c: GlossaryCandidate) {
        expandedCandidateIDs.remove(c.id)
        withAnimation(.easeInOut(duration: 0.2)) {
            candidates.removeAll { $0.id == c.id }
        }
    }
}

// MARK: - Enhance template panel

/// Right-side dock for choosing and writing Enhance templates. It lives here
/// rather than in Setup because a template is a prompt aimed at the note you're
/// looking at: docked, you can enhance, read the result, reword the instructions
/// and run it again without ever leaving the note.
private struct EnhanceTemplatePanel: View {
    @ObservedObject var templates: EnhanceTemplateStore
    /// Empty selects Thread's built-in Default; otherwise a template's UUID string.
    @Binding var selectedID: String
    /// The one template expanded for editing. Owned by the parent so opening the
    /// panel with "New Template" can land straight in the new row's editor.
    @Binding var editingID: UUID?
    var onClose: () -> Void = {}

    static let width: CGFloat = DetailPanel.columnWidth

    @FocusState private var focusedID: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 8) {
                    defaultRow
                    ForEach($templates.templates) { $template in
                        if editingID == template.id {
                            editor($template)
                        } else {
                            summary(template)
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
            // Matches the tasks column's Add row: same glyph, weight and inset, so
            // the foot of either column reads as the same kind of invitation.
            Button(action: addTemplate) {
                HStack(spacing: 9) {
                    Image(systemName: "plus.circle")
                        .font(.system(size: 14))
                    Text("New Template")
                        .font(.system(size: 12))
                    Spacer()
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        // Content insets only; see `GlossaryPanel`.
        .padding(.vertical, DetailPanel.top)
        .padding(.trailing, DetailPanel.trailing)
        .onExitCommand(perform: onClose)
        .onAppear { focus(editingID) }
        .onChange(of: editingID) { _, id in focus(id) }
    }

    private var header: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Enhance Templates")
                    .font(.system(size: 13, weight: .semibold))
                Text("^[\(templates.templates.count) template](inflect: true)")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    /// Thread's built-in instructions: selectable like any other row, but not
    /// editable — it keeps improving through app updates.
    private var defaultRow: some View {
        row(isSelected: selectedID.isEmpty, select: { selectedID = "" }) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Default")
                    .font(.system(size: 12, weight: .semibold))
                Text("Built into Thread and improved through app updates.")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func summary(_ template: EnhanceTemplate) -> some View {
        row(isSelected: selectedID == template.id.uuidString,
            select: { selectedID = template.id.uuidString }) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(displayName(template))
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                    Text(template.instructions.isEmpty
                         ? "No custom instructions"
                         : template.instructions)
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(2)
                }
                Spacer(minLength: 4)
                Button { beginEditing(template.id) } label: {
                    Image(systemName: "pencil")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit \(displayName(template))")
                .help("Edit template")
            }
        }
    }

    private func editor(_ template: Binding<EnhanceTemplate>) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                TextField("Template name", text: template.name)
                    .textFieldStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .focused($focusedID, equals: template.wrappedValue.id)
                    .onSubmit(endEditing)
                Button("Done", action: endEditing)
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Button(role: .destructive) {
                    delete(template.wrappedValue)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete \(displayName(template.wrappedValue))")
                .help("Delete template")
            }

            TextEditor(text: template.instructions)
                .font(.system(size: 11, design: .monospaced))
                .scrollContentBackground(.hidden)
                .padding(8)
                .frame(minHeight: 140)
                .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: 9))

            Text("Added to Thread's protected grounding and formatting rules.")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(0.5), lineWidth: 1)
        }
    }

    /// Shared chrome for a selectable row: click anywhere to make it the active
    /// template, with a checkmark marking the current one.
    private func row<Content: View>(isSelected: Bool,
                                    select: @escaping () -> Void,
                                    @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 4)
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(Color.accentColor)
                .opacity(isSelected ? 1 : 0)
                .accessibilityHidden(!isSelected)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(isSelected ? 0.6 : 0.4), in: .rect(cornerRadius: 12))
        .contentShape(Rectangle())
        .onTapGesture(perform: select)
    }

    private func displayName(_ template: EnhanceTemplate) -> String {
        let name = template.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? "Untitled Template" : name
    }

    private func addTemplate() {
        let id = templates.add()
        selectedID = id.uuidString
        beginEditing(id)
    }

    private func beginEditing(_ id: UUID) {
        withAnimation(.easeInOut(duration: 0.15)) { editingID = id }
    }

    private func endEditing() {
        editingID = nil
        focusedID = nil
    }

    private func focus(_ id: UUID?) {
        guard let id else { return }
        DispatchQueue.main.async { focusedID = id }
    }

    private func delete(_ template: EnhanceTemplate) {
        if selectedID == template.id.uuidString { selectedID = "" }
        if editingID == template.id { endEditing() }
        // Let SwiftUI tear down the row's TextField/TextEditor bindings before
        // removing the array element they read from.
        DispatchQueue.main.async { templates.remove(template) }
    }
}

// MARK: - Note tasks panel

/// Right-side dock for the open note's checklist, opened by the chip beside the
/// enhance bar. It replaced a strip pinned under the editor, which spent a slice
/// of every note's height on tasks whether or not the note had any, and could not
/// be put away.
private struct NoteTasksPanel: View {
    let url: URL
    @ObservedObject var store: SessionStore
    var onClose: () -> Void = {}

    static let width: CGFloat = DetailPanel.columnWidth

    @State private var tasks: [TaskItem] = []
    @State private var newTask = ""
    @State private var hovered: TaskItem.ID?

    private var remaining: Int { tasks.filter { !$0.done }.count }

    /// Renders inline Markdown (e.g. `**bold**`) in a task's text.
    private static func rendered(_ text: String) -> AttributedString {
        (try? AttributedString(
            markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(text)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if tasks.isEmpty { emptyState } else { list }
            addRow
        }
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        // Same top inset as the note title, which sits 4pt under the toolbar.
        .padding(.top, 4)
        .padding(.bottom, DetailPanel.top)
        .padding(.trailing, DetailPanel.trailing)
        .onExitCommand(perform: onClose)
        .onAppear { tasks = store.loadTasks(url) }
        .onChange(of: url) { _, moved in tasks = store.loadTasks(moved) }
        .onReceive(NotificationCenter.default.publisher(for: .threadTasksDidChange)) { note in
            // An enhance, the AI, or the global Tasks view rewrote this file.
            if (note.object as? URL) == url { tasks = store.loadTasks(url) }
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Tasks")
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(1)
            Text(subtitle)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
    }

    private var subtitle: String {
        if tasks.isEmpty { return "Nothing yet" }
        if remaining == 0 { return "All done" }
        return "\(remaining) left"
    }

    private var list: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(tasks) { row($0) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "checklist")
                .font(.system(size: 22))
                .foregroundStyle(.tertiary)
            Text("No tasks yet")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Add one below, or let Enhance pull the action items out of the transcript.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.horizontal, 20)
    }

    private func row(_ task: TaskItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Button { toggle(task) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 9) {
                    Image(systemName: task.done ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(task.done ? Color.accentColor : Color.secondary)
                    Text(Self.rendered(task.text))
                        .font(.body)
                        .strikethrough(task.done, color: .secondary)
                        .foregroundStyle(task.done ? .secondary : .primary)
                        .multilineTextAlignment(.leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer(minLength: 4)
            PersonalTaskInfoButton(note: url, task: task)
            Button { remove(task) } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .opacity(hovered == task.id ? 1 : 0)
            .accessibilityLabel("Delete task")
            .help("Delete task")
        }
        .onHover { hovered = $0 ? task.id : (hovered == task.id ? nil : hovered) }
    }

    private var addRow: some View {
        HStack(spacing: 9) {
            Image(systemName: "plus.circle")
                .font(.system(size: 14))
                .foregroundStyle(.secondary)
            TextField("Add task", text: $newTask)
                .textFieldStyle(.plain)
                .font(.system(size: 12))
                .onSubmit(add)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func toggle(_ task: TaskItem) {
        guard let i = tasks.firstIndex(where: { $0.id == task.id }) else { return }
        tasks[i].done.toggle()
        PersonalTaskLibrary.shared.setDone(tasks[i].done, task: tasks[i], in: url)
        save()
    }

    private func remove(_ task: TaskItem) {
        PersonalTaskLibrary.shared.dismiss(task: task, in: url, store: store)
        tasks.removeAll { $0.id == task.id }
        save()
    }

    private func add() {
        let trimmed = newTask.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        tasks.append(TaskItem(text: trimmed, done: false))
        newTask = ""
        PersonalTaskLibrary.shared.noteAdded(trimmed, in: url, store: store)
        save()
    }

    /// The note's own view keeps a copy of the list for the chip's count, and the
    /// global Tasks view reads the files — the notification is what keeps both true.
    private func save() {
        store.saveTasks(url, tasks: tasks)
        NotificationCenter.default.post(name: .threadTasksDidChange, object: url)
    }
}

// MARK: - Saved (read-only) detail

private struct SavedSessionView: View {
    let url: URL
    @ObservedObject var store: SessionStore
    var pane: SessionPane = .transcript
    @ObservedObject var capture: AudioCaptureController
    @ObservedObject var engine: AskEngine
    @ObservedObject var glossary: Glossary
    /// Bumped by the toolbar's Enhance button to trigger a rewrite.
    var enhanceTrigger: Int = 0
    /// Optional user-authored preferences layered onto Thread's protected
    /// Enhance instructions. Nil uses the built-in Default.
    var enhanceTemplateInstructions: String?
    @ObservedObject var enhanceTemplates: EnhanceTemplateStore
    /// Empty selects Thread's built-in Default; otherwise a template's UUID string.
    @Binding var selectedEnhanceTemplateID: String
    /// Display name for the selected template, resolved by the parent.
    var enhanceTemplateName: String
    /// False in the compact window, where the note fills the frame instead of
    /// sitting in a panel paired with the sidebar's.
    var insetPanel: Bool = true
    @Binding var isEnhancing: Bool
    /// When true (a just-promoted notes-only note), focus the notes editor on
    /// appear so the user can keep typing without clicking.
    var autofocusNotes: Bool = false
    /// The note New Note just created. On leave, an untouched file is removed.
    var blankNoteURL: Binding<URL?> = .constant(nil)
    /// First-run prompt on the practice note. Done dismisses it.
    var practice: Bool = false
    var onPracticeDone: () -> Void = {}
    /// Runs the enhance through the parent rather than calling `enhance()` here.
    var onEnhance: () -> Void = {}
    var onOpenTemplates: (Bool) -> Void = { _ in }
    /// True while this note's tasks are docked on the right, so the chip that opens
    /// them can read as pressed and offer to close them again.
    var tasksOpen: Bool = false
    var onToggleTasks: () -> Void = {}
    /// True when the ask bar should float over the panes; the parent decides, since
    /// the toolbar's chat glyph stands in wherever this bar has no room.
    var showsAsk: Bool = false
    /// Bumped by ⌘L to open and focus the ask bar.
    var askFocusRequest: Int = 0
    /// Recording consent is up. The page blurs the same way an open chat thread does.
    var consenting: Bool = false
    /// Called after a rename changes the file URL, so the parent can re-select it.
    var onRename: (URL) -> Void = { _ in }
    /// Opens one meeting from the series summary.
    var onOpenNote: (URL) -> Void = { _ in }
    @Environment(\.colorScheme) private var scheme
    /// Reports glossary corrections detected during an enhance, for the panel.
    var onCandidates: ([GlossaryCandidate]) -> Void = { _ in }
    @State private var segments: [TranscriptSegment] = []
    @State private var lines: [ParsedLine] = []
    /// The note text. A class held by @State so keystrokes do not redraw this view.
    @State private var noteBuffer = NoteBuffer()
    @State private var loadedNotes = ""
    private var notes: String {
        get {
            noteBuffer.flush()
            return noteBuffer.markdown
        }
        nonmutating set { noteBuffer.markdown = newValue }
    }
    @State private var tasks: [TaskItem] = []
    @State private var saveTask: Task<Void, Never>?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    @State private var hoveringTasks = false
    @AppStorage(SlackMCP.enabledKey) private var slackEnabled = false
    @ObservedObject private var slackActivity = SlackCanvasActivity.shared
    @State private var slackCanvasURL: String?
    @State private var slackBusy = false
    @State private var hoveringSlack = false
    @State private var slackError: String?
    /// True while this note's chat thread is open, which soft-focuses the panes
    /// behind it the way the old floating Ask panel did.
    @State private var askThreadOpen = false
    @FocusState private var titleFocused: Bool
    /// True once an append recording targeting *this* file has begun, so a later
    /// Stop reloads the newly-written segments from disk.
    @State private var didAppendHere = false
    @State private var enhanceError: String?
    /// The file whose transcript is already parsed. Notes open without it.
    @State private var loadedTranscriptURL: URL?
    @State private var eventInfo: CalendarNoteInfo?
    @State private var peopleOpen = false

    /// A recording is in progress and it's appending into this session.
    private var isAppendingHere: Bool {
        capture.isActive && capture.appendTarget == url
    }

    private var items: [TranscriptItem] {
        lines.map { TranscriptItem(id: $0.id.uuidString, speaker: $0.speaker, text: $0.text,
                                   isLive: false, speakerName: $0.speakerName) }
    }

    var body: some View {
        Group {
            if pane == .notes {
                if isSeriesNote {
                    seriesBody
                } else {
                    // The editor gets the whole pane: tasks live in the docked column
                    // the header's chip opens, not in a strip below this.
                    ObservedNoteEditor(buffer: noteBuffer,
                                       autofocus: autofocusNotes,
                                       onEnhanceBlock: engine.isAvailable ? enhanceBlock : nil,
                                       bottomInset: showsAsk && !practice ? NoteAskBar.clearance : 0,
                                       onEdit: { scheduleSave($0) })
                        .id(url)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.leading, 4)
                }
            } else {
                transcript
            }
        }
        // The header already sits above the text. Masking the scrolling note to
        // fade that edge redrew the whole note on every scroll movement.
        .padding(.bottom, insetPanel ? DetailPanel.contentBottom : 0)
        // Pinned below the toolbar rather than inside it: as a toolbar item the
        // title shared a glass pill with its neighbour, and its width dragged the
        // centred Transcript/Notes switcher off centre.
        .safeAreaInset(edge: .top) { header }
        // The note itself, title included, softens behind an open chat thread and
        // behind recording consent. Twice the old Ask panel's radius: the text sits
        // directly on the note and needs the page pushed further back.
        .blur(radius: (showsAsk && askThreadOpen) || consenting || practice ? 14 : 0)
        .animation(.easeInOut(duration: 0.2), value: askThreadOpen)
        .animation(.easeInOut(duration: 0.2), value: consenting)
        .animation(.easeInOut(duration: 0.2), value: practice)
        .overlay {
            if practice { practiceCard }
        }
        .overlay(alignment: .bottom) {
            if !practice { askBar }
        }
        .navigationTitle("")
        .detailPanelBackground(inset: insetPanel)
        .onAppear { load(url); reloadEventInfo(url) }
        .onChange(of: url) { oldURL, newURL in
            // `url` is already the note just opened. Save the editor into the
            // one being left, or the previous summary lands in the new file.
            flushSave(to: oldURL)
            editingTitle = false
            peopleOpen = false
            load(newURL)
            reloadEventInfo(newURL)
        }
        .onChange(of: pane) { _, newPane in
            if newPane == .transcript { loadTranscript(url) }
        }
        .onChange(of: enhanceTrigger) { _, _ in enhance() }
        .onChange(of: capture.isActive) { _, active in
            if active {
                if capture.appendTarget == url { didAppendHere = true }
            } else if didAppendHere {
                // The appended segment just finished writing — reload from disk so
                // the transcript shows both segments with dividers.
                didAppendHere = false
                reloadTranscript()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadTasksDidChange)) { note in
            // The AI (or another view) changed this file's tasks — reload them.
            if (note.object as? URL) == url {
                tasks = store.loadTasks(url)
                if notes == loadedNotes {
                    notes = store.loadNotes(url)
                    loadedNotes = notes
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadSlackCanvasDidChange)) { note in
            if (note.object as? URL) == url {
                slackCanvasURL = store.slackCanvasURL(of: url)
                if notes == loadedNotes {
                    notes = store.loadNotes(url)
                    loadedNotes = notes
                    tasks = store.loadTasks(url)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadApplyCorrection)) { note in
            guard let req = note.object as? CorrectionRequest, req.url == url else { return }
            applyCorrection(variant: req.variant, canonical: req.canonical)
        }
        .onReceive(NotificationCenter.default.publisher(for: .threadFlushNotes)) { note in
            if note.object == nil || (note.object as? URL) == url { flushSave() }
        }
        .onDisappear {
            flushSave()
            if blankNoteURL.wrappedValue == url {
                store.discardIfUntouched(url)
                blankNoteURL.wrappedValue = nil
            }
        }
    }

    private func practiceRow(symbol: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 16, height: 16)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// First-run prompt. The note behind it uses the same blur as recording consent.
    private var practiceCard: some View {
        ZStack {
            Color.clear
                .contentShape(Rectangle())
            VStack(alignment: .leading, spacing: 14) {
                Text("Record this note")
                    .font(.system(size: 18, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                practiceRow(symbol: "sidebar.left",
                            text: "The sidebar icon, at the top left, opens the list of notes.")
                practiceRow(symbol: "translate",
                            text: "Set languages first. The translate button is beside record. Up to three extra languages for a call.")
                practiceRow(symbol: "waveform",
                            text: "The waveform starts the recording. You and the meeting are written on Transcript.")
                practiceRow(symbol: "sparkles",
                            text: "Under the title, choose a summary template. Enhance writes it when you stop, or when you run it.")
                HStack {
                    Spacer()
                    Button("Done", action: onPracticeDone)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                }
            }
            .padding(20)
            .frame(maxWidth: 500, alignment: .leading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
    }

    /// This note's chat. Clipped and inset to the panel so the dim it draws stops at
    /// the panel's rounded edge rather than bleeding into the gutters either side.
    @ViewBuilder private var askBar: some View {
        if showsAsk {
            NoteAskBar(url: url, engine: engine,
                       evidence: askEvidence,
                       focusRequest: askFocusRequest, threadOpen: $askThreadOpen)
                .clipShape(RoundedRectangle(cornerRadius: DetailPanel.radius,
                                            style: .continuous))
                .padding(insetPanel ? DetailPanel.insets : EdgeInsets())
        }
    }

    /// Note title, date, and (on the notes side) the enhance bar, pinned just below
    /// the toolbar. The 24pt leading margin matches the note and the transcript.
    /// Double-click to rename.
    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            if editingTitle {
                TextField("Title", text: $titleDraft)
                    .textFieldStyle(.plain)
                    .font(.system(size: 15, weight: .semibold))
                    .focused($titleFocused)
                    .onSubmit(commitRename)
                    .onExitCommand { editingTitle = false }
            } else {
                Text(store.seriesDisplayName(of: url) ?? url.deletingPathExtension().lastPathComponent)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2, perform: beginRename)
                    .help(url.deletingPathExtension().lastPathComponent)
            }
            HStack(spacing: 8) {
                Text((eventInfo?.start ?? store.createdAt(of: url)).formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                if let eventInfo, !eventInfo.people.isEmpty {
                    Button {
                        withAnimation(.easeInOut(duration: 0.16)) { peopleOpen.toggle() }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "person.2")
                            Text("\(eventInfo.people.count)")
                        }
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(peopleOpen ? "Hide people" : "Show people")
                }
            }
            if pane == .notes {
                VStack(alignment: .leading, spacing: 6) {
                    // One row while the note is wide. When a tasks column takes the
                    // room, the count drops onto its own line instead of wrapping
                    // inside the pill.
                    ViewThatFits(in: .horizontal) {
                        noteMetaRow(includeTasks: true)
                        VStack(alignment: .leading, spacing: 6) {
                            noteMetaRow(includeTasks: false)
                            if showFinishedChips, !isSeriesNote { tasksChip }
                        }
                    }
                    if peopleOpen, let eventInfo, !eventInfo.people.isEmpty {
                        CalendarChipFlow(spacing: 6) {
                            ForEach(eventInfo.people, id: \.self) { name in
                                Text(name)
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(Capsule().fill(Color.primary.opacity(0.08)))
                            }
                        }
                    }
                    if let enhanceError {
                        Text(enhanceError)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let slackError {
                        Text(slackError)
                            .font(.system(size: 11))
                            .foregroundStyle(Color(nsColor: .systemRed))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 24)
        .padding(.trailing, 20)
        .padding(.top, 4)
        .padding(.bottom, 10)
        .background(alignment: .top) {
            // Same top edge as the card. A square here ran through the rounded
            // corners and kept going above the panel. Dark uses the note's glass.
            let shape = UnevenRoundedRectangle(topLeadingRadius: DetailPanel.radius,
                                               bottomLeadingRadius: 0,
                                               bottomTrailingRadius: 0,
                                               topTrailingRadius: DetailPanel.radius,
                                               style: .continuous)
            Group {
                if scheme == .dark {
                    // Material only. The glass rim around this cover was the
                    // line under the date. The card behind already has the glass.
                    VisualEffectView(material: .sidebar)
                        .clipShape(shape)
                } else {
                    shape.fill(SessionDetailView.panelFadeColor(scheme))
                }
            }
            .padding(.horizontal, DetailPanel.leading)
            .padding(.top, DetailPanel.top)
            .ignoresSafeArea(edges: .top)
            .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            // Only the empty inset under the header. A longer wash sat on the
            // first line, so the top of the note looked faded before it scrolled.
            Group {
                if scheme == .dark {
                    VisualEffectView(material: .sidebar)
                        .mask {
                            LinearGradient(
                                stops: [
                                    .init(color: .black, location: 0),
                                    .init(color: .black.opacity(0.35), location: 0.4),
                                    .init(color: .clear, location: 1)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                } else {
                    LinearGradient(
                        stops: [
                            .init(color: SessionDetailView.panelFadeColor(scheme), location: 0),
                            .init(color: SessionDetailView.panelFadeColor(scheme).opacity(0.35), location: 0.4),
                            .init(color: SessionDetailView.panelFadeColor(scheme).opacity(0), location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                }
            }
            .frame(height: 14)
            .padding(.horizontal, DetailPanel.leading)
            .offset(y: 14)
            .allowsHitTesting(false)
        }
    }

    private func reloadEventInfo(_ url: URL) {
        eventInfo = store.eventInfo(of: url)
    }

    /// Slack and Tasks wait until this note is no longer being transcribed.
    private var showFinishedChips: Bool { !isAppendingHere }

    private var isSeriesNote: Bool { store.seriesDisplayName(of: url) != nil }

    private var seriesSummaryText: String {
        let prose = SeriesSummaryText.prose(notes)
        if prose.isEmpty || SeriesSummaryText.looksLikeJSON(prose) {
            return "Summarizing this series…"
        }
        return prose
    }

    /// The model summary, then each meeting in the series, in the recent-meetings shape.
    private var seriesBody: some View {
        let meetings = store.seriesMeetings(of: url)
        return ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Text(seriesSummaryText)
                    .font(.system(size: 13))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if !meetings.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Meetings")
                            .font(.system(size: 13, weight: .semibold))
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(meetings.enumerated()), id: \.element.url) { index, meeting in
                                if index > 0 {
                                    Rectangle()
                                        .fill(.primary.opacity(0.12))
                                        .frame(height: 1)
                                }
                                Button {
                                    onOpenNote(meeting.url)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                                            Text(meeting.when.formatted(date: .abbreviated, time: .shortened))
                                                .font(.system(size: 13, weight: .semibold))
                                                .lineLimit(1)
                                            Spacer(minLength: 8)
                                        }
                                        if !meeting.line.isEmpty {
                                            Text(meeting.line)
                                                .font(.system(size: 12))
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                        }
                                    }
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 10)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.leading, 24)
            .padding(.trailing, 20)
            .padding(.top, 8)
            .padding(.bottom, showsAsk ? NoteAskBar.clearance : 24)
        }
    }

    /// Own pill on every note. The stroke sits outside the menu, which clips a label border.
    private var folderChip: some View {
        Menu {
            ForEach(eventFolders, id: \.url) { dest in
                Button(dest.title) { moveNote(to: dest.url) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "folder.badge.plus")
                    .font(.system(size: 13, weight: .regular))
                    .symbolRenderingMode(.monochrome)
                if let name = noteFolderName {
                    Text(name)
                        .lineLimit(1)
                }
            }
            .font(.system(size: 13))
            .foregroundStyle(.secondary)
            .padding(.horizontal, noteFolderName == nil ? 0 : 12)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .tint(.secondary)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: true, vertical: false)
        .frame(minWidth: OutlineChip.height)
        .frame(height: OutlineChip.height)
        .overlay {
            Capsule().strokeBorder(.primary.opacity(0.16), lineWidth: 1)
        }
        .disabled(eventFolders.isEmpty)
        .help("Move to folder")
    }

    private var eventFolders: [(url: URL, title: String)] {
        folderChoices(in: store, skipping: url.deletingLastPathComponent())
    }

    /// Nil while the note sits in My Notes. A folder shows its name next to the icon.
    private var noteFolderName: String? {
        let parent = url.deletingLastPathComponent()
        if store.isInbox(parent) { return nil }
        return parent.lastPathComponent
    }

    private func moveNote(to folder: URL) {
        guard let dest = store.move(url, to: folder) else { return }
        onRename(dest)
    }

    /// Template, and — when there is room — the tasks count.
    @ViewBuilder private func noteMetaRow(includeTasks: Bool) -> some View {
        HStack(spacing: 8) {
            folderChip
            EnhanceBar(templates: enhanceTemplates,
                       selectedID: $selectedEnhanceTemplateID,
                       name: enhanceTemplateName,
                       isEnhancing: isEnhancing,
                       isAvailable: engine.isAvailable,
                       unavailableReason: engine.unavailableReason,
                       onEnhance: onEnhance,
                       onOpenTemplates: onOpenTemplates)
            if slackEnabled, showFinishedChips, !isSeriesNote {
                slackPill
            }
            if includeTasks, showFinishedChips, !isSeriesNote {
                tasksChip
            }
        }
    }

    /// Same capsule as the template pill. Create pushes once; Open returns to that canvas.
    private var slackPill: some View {
        let busy = slackActivity.phase != .idle
        return Button(action: pushSlackCanvas) {
            HStack(spacing: 5) {
                Image("Slack")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                if busy {
                    Text(slackActivity.label)
                        .font(.system(size: 13))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: true)
                    PillSpinner()
                }
            }
            .padding(.horizontal, busy ? 12 : 0)
            .frame(minWidth: OutlineChip.height)
            .frame(height: OutlineChip.height)
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.16), lineWidth: 1)
            }
            .background {
                if hoveringSlack { Capsule().fill(Color.primary.opacity(0.06)) }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(slackBusy || slackActivity.phase != .idle)
        .onHover { hoveringSlack = $0 }
        .accessibilityLabel(slackCanvasURL == nil ? "Create Slack canvas" : "Open Slack canvas")
        .help(slackCanvasURL == nil
              ? "Create a Slack canvas from this note and transcript"
              : "Open the Slack canvas")
    }

    /// Create pushes once and can notify. Open updates the canvas when the note
    /// changed, or makes a new one if Slack no longer has it, then opens it.
    private func pushSlackCanvas() {
        guard !slackBusy else { return }
        slackBusy = true
        slackError = nil
        let title = url.deletingPathExtension().lastPathComponent
        let note = notes
        let taskItems = tasks
        let transcript = store.rawTranscript(of: url)
        let fileURL = url
        let existingURL = slackCanvasURL.flatMap { URL(string: $0) }
        let existingID = store.slackCanvasID(of: url)
        let storedHash = store.slackCanvasHash(of: url)
        Task {
            defer { SlackCanvasActivity.shared.set(.idle) }
            do {
                let attendees = await SlackCanvasPush.attendeeMarkdown(on: fileURL, store: store)
                let links = await SlackCanvasPush.canvasLinks(on: fileURL, store: store)
                let name = SlackCanvasPush.canvasName(for: fileURL, store: store)
                let when = SlackCanvasPush.meetingDateLine(for: fileURL, store: store)
                if let existingURL, let existingID {
                    let opened = try await SlackCanvasPush.prepareOpen(
                        id: existingID, url: existingURL, title: name,
                        notes: note, transcript: transcript, tasks: taskItems,
                        attendees: attendees, links: links, when: when, storedHash: storedHash)
                    store.setSlackCanvas(id: opened.id, url: opened.url.absoluteString,
                                         hash: opened.hash, on: fileURL)
                    slackCanvasURL = opened.url.absoluteString
                    let wrote = opened.id != existingID || opened.hash != storedHash
                    if wrote {
                        try await SlackCanvasPush.notifyCanvas(
                            title: title, url: opened.url, updated: opened.id == existingID)
                    }
                    NSWorkspace.shared.open(opened.url)
                } else {
                    SlackCanvasActivity.shared.set(.creating)
                    let created = try await SlackCanvasPush.create(
                        title: name, notes: note, transcript: transcript, tasks: taskItems, attendees: attendees, links: links, when: when)
                    let hash = SlackCanvasPush.contentHash(title: name, notes: note, transcript: transcript, tasks: taskItems, attendees: attendees, links: links, when: when)
                    store.setSlackCanvas(id: created.id, url: created.url.absoluteString,
                                         hash: hash, on: fileURL)
                    slackCanvasURL = created.url.absoluteString
                    try await SlackCanvasPush.notifyCanvas(title: title, url: created.url, updated: false)
                }
            } catch {
                slackError = error.localizedDescription
            }
            slackBusy = false
        }
    }

    /// Opens or closes the tasks column. The count is what's still outstanding, so
    /// the chip alone answers "is there anything left on this note" without the list
    /// having to be on screen.
    private var tasksChip: some View {
        Button(action: onToggleTasks) {
            HStack(spacing: 5) {
                Image(systemName: "checklist")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text(tasksChipLabel)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: true)
            }
            .modifier(OutlineChip())
            .background {
                if tasksOpen || hoveringTasks {
                    Capsule().fill(Color.primary.opacity(tasksOpen ? 0.1 : 0.06))
                }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hoveringTasks = $0 }
        .accessibilityLabel(tasksOpen ? "Hide tasks" : "Show tasks")
        .help(tasksOpen ? "Hide tasks" : "Show tasks")
    }

    private var tasksChipLabel: String {
        let open = tasks.filter { !$0.done }.count
        if tasks.isEmpty { return "Tasks" }
        if open == 0 { return "All done" }
        return open == 1 ? "1 task" : "\(open) tasks"
    }

    private func beginRename() {
        titleDraft = url.deletingPathExtension().lastPathComponent
        editingTitle = true
        DispatchQueue.main.async { titleFocused = true }
    }

    private func commitRename() {
        editingTitle = false
        // Persist pending editor changes before moving the backing file; otherwise
        // onDisappear could recreate the old path with the unsaved draft.
        flushSave()
        if let newURL = store.rename(url, to: titleDraft) {
            glossary.noteMoved(from: url, to: newURL)
            engine.noteConversationMoved(from: url, to: newURL)
            onRename(newURL)
        }
    }

    /// Rewrites the notes into clean, structured meeting notes using the current
    /// notes as anchors plus the transcript. Updates the editor in place and
    /// persists the result.
    private func enhance() {
        guard !isEnhancing, engine.isAvailable else { return }
        isEnhancing = true
        enhanceError = nil
        // Clean the stored transcript with already-learned terms and refresh the
        // displayed segments, so both the transcript pane and the summary read right.
        let extras = store.extraLanguages(of: url)
        if store.applyTextTransform({ glossary.correctMeeting($0, extraLanguageIDs: extras) }, to: url) {
            reloadTranscript()
        }
        let anchors = Self.anchors(notes: notes, tasks: tasks)
        let existing = tasks
        // Glossary: apply *confirmed* terms so the summary reads correctly, and
        // separately detect new corrections (from the user's notes) to suggest.
        // New detections aren't auto-applied — a phonetic match can be wrong, so
        // the user confirms them in the panel; once saved they apply next time.
        // Detection scans the full transcript (all segments) so nothing is missed.
        let fullRaw = lines
            .map { "\($0.speaker.rawValue): \($0.text)" }
            .joined(separator: "\n")
        let candidates = glossary.detectCandidates(notes: anchors,
                                                   transcript: glossary.correctMeeting(fullRaw, extraLanguageIDs: extras),
                                                   noteURL: url,
                                                   extraLanguageIDs: extras)
        let target = url
        saveTask?.cancel()
        Task { @MainActor in
            defer { isEnhancing = false }
            // For multi-segment sessions, cache a mini-summary of each older
            // segment once, so enhance reuses those instead of re-reading the
            // whole history every time. Only the latest recording is read raw.
            var segs = segments
            let latest = segs.count - 1
            if latest > 0 {
                var newlyCached: [Int: String] = [:]
                for i in 0..<latest where (segs[i].summary?.isEmpty ?? true) {
                    if Task.isCancelled { break }
                    let segText = segs[i].lines
                        .map { "\($0.speakerName ?? $0.speaker.rawValue): \($0.text)" }
                        .joined(separator: "\n")
                    if let s = await engine.summarizeSegment(segText) { newlyCached[i] = s }
                }
                if !newlyCached.isEmpty {
                    store.cacheSegmentSummaries(to: target, newlyCached)
                    guard target == url else { return }
                    reloadTranscript()
                    segs = segments
                }
            }
            // Cached summaries for older segments + raw latest. `engine.enhance`
            // condenses internally if the latest recording is very long.
            let transcript = glossary.correctMeeting(Self.enhanceEvidence(segs), extraLanguageIDs: extras)
            // Stream the model output straight into the editor so the notes fill
            // in live. `scheduleSave` is suppressed while enhancing, so these
            // partial writes never touch disk.
            let personal = UserDefaults.standard.bool(forKey: AppSettings.personalTasksEnabledKey)
            let enhanced = await engine.enhance(
                notes: anchors,
                transcript: transcript,
                customInstructions: enhanceTemplateInstructions,
                extractTasks: !personal
            ) { partial in
                guard target == url else { return }
                notes = partial
            }
            guard let enhanced, target == url else {
                // Nothing came back — restore what the editor had before streaming.
                notes = loadedNotes
                if LLMRouting.usesCloud {
                    enhanceError = CloudLLM.setupHint
                }
                return
            }
            enhanceError = nil
            let split = SessionStore.splitActionItems(from: enhanced.notesMarkdown)
            let merged: [TaskItem]
            if personal {
                merged = await PersonalTaskLibrary.shared.checklist(
                    existing: existing,
                    transcript: transcript,
                    noteURL: target,
                    store: store
                )
            } else {
                merged = SessionStore.mergeTasks(
                    new: split.tasks + (enhanced.actionItems ?? []),
                    existing: existing
                )
            }
            notes = split.notes
            tasks = merged
            store.saveNotesAndTasks(target, notes: split.notes, tasks: merged)
            loadedNotes = split.notes
            // Surface any detected corrections for the user to save to the glossary.
            onCandidates(candidates)
        }
    }

    /// What the ask field answers from. The same evidence inline enhance reads —
    /// this note's segments plus the in-progress recording when one is feeding it —
    /// with two differences: the notes the user has typed are included, since a
    /// question can be about those, and the sentence still being spoken comes along
    /// too. Enhance leaves that out because it writes the words into the document;
    /// asking only reads them, and "what did they just say" is usually about exactly
    /// that sentence.
    private func askEvidence() -> AskEngine.NoteEvidence {
        var parts = [Self.enhanceEvidence(segments)]
        var pending = ""
        if isAppendingHere {
            let live = capture.entries
                .map { entry -> String in
                    if let name = entry.speakerName,
                       !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return "\(name): \(entry.text)"
                    }
                    return "\(entry.speaker.rawValue): \(entry.text)"
                }
                .joined(separator: "\n")
            if !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("Latest recording (in progress):\n" + live)
            }
            pending = Self.spokenNow(capture)
        }
        let transcript = glossary.correctMeeting(
            parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n"),
            extraLanguageIDs: store.extraLanguages(of: url)
        )
        return AskEngine.NoteEvidence(
            title: url.deletingPathExtension().lastPathComponent,
            notes: Self.anchors(notes: notes, tasks: tasks),
            transcript: transcript,
            pending: pending,
            isRecording: isAppendingHere
        )
    }

    /// The volatile lines: whatever the recognizer currently thinks is being said.
    static func spokenNow(_ capture: AudioCaptureController) -> String {
        var lines: [String] = []
        if !capture.youVolatile.isEmpty {
            lines.append("\(capture.localUserName ?? "You"): \(capture.youVolatile)")
        }
        if !capture.meetingVolatile.isEmpty {
            lines.append("\(capture.meetingVolatileSpeaker ?? "Meeting"): \(capture.meetingVolatile)")
        }
        if !capture.youPeerVolatile.isEmpty {
            lines.append("\(capture.youPeerName ?? "Extra"): \(capture.youPeerVolatile)")
        }
        if !capture.meetingPeerVolatile.isEmpty {
            lines.append("\(capture.meetingPeerName ?? "Extra"): \(capture.meetingPeerVolatile)")
        }
        for phase in capture.youPhases {
            lines.append("\(phase.speakerName ?? capture.localUserName ?? "You"): \(phase.title)")
        }
        for phase in capture.meetingPhases {
            lines.append("\(phase.speakerName ?? "Meeting"): \(phase.title)")
        }
        return lines.joined(separator: "\n")
    }

    /// Inline collaborator hook for the notes editor: enhances a single hovered
    /// block in place, grounded in this session's transcript (glossary-corrected,
    /// with cached summaries for older segments). Streams partials back into the
    /// editor and returns the finished block Markdown, or nil to leave it as-is.
    private func enhanceBlock(_ block: String,
                              onPartial: @escaping (String) -> Void) async -> String? {
        var parts = [Self.enhanceEvidence(segments)]
        // While a recording is appending into this note, fold in the in-progress
        // transcript (committed lines only — skip the still-changing volatile
        // partials) so a mid-meeting enhance is grounded on what was just said.
        if isAppendingHere {
            let live = capture.entries
                .map { "\($0.speaker.rawValue): \($0.text)" }
                .joined(separator: "\n")
            if !live.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                parts.append("Latest recording (in progress):\n" + live)
            }
        }
        let evidence = glossary.correctMeeting(
            parts.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n"),
            extraLanguageIDs: store.extraLanguages(of: url)
        )
        let result = await engine.enhanceBlock(block, transcript: evidence) { partial in
            onPartial(partial)
        }
        if result == nil, LLMRouting.usesCloud {
            enhanceError = CloudLLM.setupHint
        }
        return result
    }

    /// Applies an accepted glossary correction to this note in place — notes,
    /// tasks, AND the stored transcript (whole-word, case-insensitive) — then
    /// reloads so every pane reflects the fix immediately.
    private func applyCorrection(variant: String, canonical: String) {
        flushSave()
        if store.applyCorrection(to: url, variant: variant, canonical: canonical) {
            load(url)
        }
    }

    /// Grounds a re-enhance on the existing summary plus the current task list
    /// (with completion state) so it builds on them rather than the raw
    /// transcript alone.
    static func anchors(notes: String, tasks: [TaskItem]) -> String {
        guard !tasks.isEmpty else { return notes }
        let list = SessionStore.tasksMarkdown(tasks)
        let base = notes.isEmpty ? "" : notes + "\n\n"
        return base + "Current tasks:\n" + list
    }

    /// Builds the transcript the enhancer reads: cached mini-summaries for older
    /// recordings plus the latest recording in full. Falls back to raw text for
    /// any older segment that has no cached summary yet.
    static func enhanceEvidence(_ segs: [TranscriptSegment]) -> String {
        guard !segs.isEmpty else { return "" }
        let latest = segs.count - 1
        var parts: [String] = []
        for i in 0..<latest {
            if let s = segs[i].summary, !s.isEmpty {
                parts.append("Earlier recording \(i + 1) summary:\n\(s)")
            } else {
                let raw = segs[i].lines
                    .map { "\($0.speakerName ?? $0.speaker.rawValue): \($0.text)" }
                    .joined(separator: "\n")
                if !raw.isEmpty { parts.append("Earlier recording \(i + 1):\n\(raw)") }
            }
        }
        let latestRaw = segs[latest].lines
            .map { "\($0.speakerName ?? $0.speaker.rawValue): \($0.text)" }
            .joined(separator: "\n")
        if !latestRaw.isEmpty {
            parts.append(latest == 0 ? latestRaw : "Latest recording:\n\(latestRaw)")
        }
        return parts.joined(separator: "\n\n")
    }

    /// Dividers appear only once there are 2+ segments (a lone recording reads
    /// as one clean block). While appending, the in-progress live run counts as
    /// an extra segment, so a divider appears above the existing content too.
    private var showDividers: Bool {
        (segments.count + (isAppendingHere ? 1 : 0)) >= 2
    }

    private var transcript: some View {
        Group {
            if segments.isEmpty && !isAppendingHere {
                Color.clear
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 14) {
                            ForEach(segments) { seg in
                                if showDividers {
                                    SegmentDivider(start: seg.start ?? store.createdAt(of: url),
                                                   end: seg.end, live: false)
                                }
                                GroupedTranscript(items: seg.lines.map {
                                    TranscriptItem(id: $0.id.uuidString, speaker: $0.speaker,
                                                   text: $0.text, isLive: false,
                                                   speakerName: $0.speakerName)
                                }).equatable()
                            }
                            if isAppendingHere {
                                if showDividers {
                                    SegmentDivider(start: capture.startedAt ?? Date(),
                                                   end: nil, live: true)
                                }
                                AppendingLiveTranscript(lines: capture.lines, proxy: proxy)
                            }
                            Color.clear.frame(height: 1).id("bottom")
                        }
                        .padding(20)
                        .padding(.leading, 4)
                    }
                    .scrollContentBackground(.hidden)
                    // Lets the last bubble be scrolled clear of the floating ask
                    // field while the transcript still runs to the pane's edge.
                    .contentMargins(.bottom, showsAsk ? NoteAskBar.clearance : 0,
                                    for: .scrollContent)
                }
            }
        }
    }

    private func load(_ url: URL) {
        let text = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        let parts = SessionStore.components(of: text)
        notes = parts.notes
        loadedNotes = notes
        tasks = SessionStore.parseTasks(parts.tasks)
        slackCanvasURL = store.slackCanvasURL(of: url)
        segments = []
        lines = []
        loadedTranscriptURL = nil
        if pane == .transcript { loadTranscript(url) }
    }

    /// The transcript is the slow part of opening a note, and a click lands on
    /// Notes, so it waits until that pane is actually shown.
    private func loadTranscript(_ url: URL) {
        guard loadedTranscriptURL != url else { return }
        segments = store.loadSegments(url)
        lines = segments.flatMap { $0.lines }
        loadedTranscriptURL = url
    }

    /// Reloads only the transcript segments (used after an append finishes) so the
    /// notes editor / tasks aren't disturbed.
    private func reloadTranscript() {
        loadedTranscriptURL = nil
        loadTranscript(url)
    }

    /// Debounced write so we don't hit disk on every keystroke.
    private func scheduleSave(_ value: String) {
        // Don't persist the partial text streamed in while enhancing — the final
        // split result is saved explicitly when enhance completes.
        guard !isEnhancing else { return }
        guard value != loadedNotes else { return }
        saveTask?.cancel()
        let target = url
        saveTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled else { return }
            store.saveNotes(target, notes: value)
            loadedNotes = value
        }
    }

    private func flushSave(to target: URL? = nil) {
        saveTask?.cancel()
        saveTask = nil
        guard notes != loadedNotes else { return }
        store.saveNotes(target ?? url, notes: notes)
        loadedNotes = notes
    }
}

// MARK: - Shared components

private func phaseItems(_ phases: [LivePhase], speaker: Speaker) -> [TranscriptItem] {
    phases.map {
        TranscriptItem(id: "phase-\(speaker.rawValue)-\($0.id)", speaker: speaker, text: $0.title,
                       isLive: true, speakerName: $0.speakerName, at: $0.at)
    }
}

private struct TranscriptItem: Identifiable {
    let id: String
    let speaker: Speaker
    let text: String
    let isLive: Bool
    var speakerName: String? = nil
    /// Spoken time, so a line still translating sits where it was said.
    var at: Date = .distantFuture
}

/// A subtle centered separator between transcript segments, showing the
/// recording's time range (`start – end`), start-only for a legacy/unknown end,
/// or `start – recording` while a segment is being captured.
private struct SegmentDivider: View {
    let start: Date
    let end: Date?
    var live: Bool = false

    private var label: String {
        let day = start.formatted(.dateTime.month(.abbreviated).day().year())
        let startT = start.formatted(date: .omitted, time: .shortened)
        if live { return "\(day) · \(startT) – recording" }
        if let end { return "\(day) · \(startT) – \(end.formatted(date: .omitted, time: .shortened))" }
        return "\(day) · \(startT)"
    }

    var body: some View {
        HStack(spacing: 10) {
            Rectangle().fill(.secondary.opacity(0.25)).frame(height: 1)
            Text(label)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .fixedSize()
            Rectangle().fill(.secondary.opacity(0.25)).frame(height: 1)
        }
        .padding(.vertical, 4)
    }
}

/// The in-progress lines of an append, drawn on their own so a new word updates
/// this tail and not the saved note around it.
private struct AppendingLiveTranscript: View {
    @ObservedObject var lines: LiveLines
    var proxy: ScrollViewProxy
    @State private var lastDraftFollow = Date.distantPast
    @AppStorage(AppSettings.transcriptFinalOnlyKey) private var finalLinesOnly = false

    private var committed: [TranscriptItem] {
        lines.entries.map {
            TranscriptItem(id: $0.id.uuidString, speaker: $0.speaker, text: $0.text,
                           isLive: false, speakerName: $0.speakerName, at: $0.startedAt)
        }
    }

    private var draft: [TranscriptItem] {
        if finalLinesOnly { return [] }
        var result: [TranscriptItem] = []
        if !lines.youVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-you", speaker: .you, text: lines.youVolatile,
                                         isLive: true, speakerName: lines.localUserName))
        }
        if !lines.meetingVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-meeting", speaker: .meeting, text: lines.meetingVolatile,
                                         isLive: true, speakerName: lines.meetingVolatileSpeaker))
        }
        if !lines.youPeerVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-you-peer", speaker: .you, text: lines.youPeerVolatile,
                                         isLive: true, speakerName: lines.youPeerName))
        }
        if !lines.meetingPeerVolatile.isEmpty {
            result.append(TranscriptItem(id: "live-meeting-peer", speaker: .meeting, text: lines.meetingPeerVolatile,
                                         isLive: true, speakerName: lines.meetingPeerName))
        }
        result.append(contentsOf: phaseItems(lines.youPhases, speaker: .you))
        result.append(contentsOf: phaseItems(lines.meetingPhases, speaker: .meeting))
        return result
    }

    private var items: [TranscriptItem] {
        (committed + draft).sorted { $0.at < $1.at }
    }

    var body: some View {
        GroupedTranscript(items: items)
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: lines.entries.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo("bottom", anchor: .bottom)
                }
            }
            .onChange(of: lines.youVolatile) { _, _ in followDraft() }
            .onChange(of: lines.meetingVolatile) { _, _ in followDraft() }
            .onChange(of: lines.youPeerVolatile) { _, _ in followDraft() }
            .onChange(of: lines.meetingPeerVolatile) { _, _ in followDraft() }
            .onChange(of: lines.youPhases) { _, _ in followDraft() }
            .onChange(of: lines.meetingPhases) { _, _ in followDraft() }
    }

    private func followDraft() {
        let now = Date()
        guard now.timeIntervalSince(lastDraftFollow) > 0.4 else { return }
        lastDraftFollow = now
        proxy.scrollTo("bottom", anchor: .bottom)
    }
}

/// Renders transcript items with consecutive same-speaker messages grouped
/// under a single speaker label.
private struct GroupedTranscript: View, Equatable {
    let items: [TranscriptItem]
    @AppStorage(AppSettings.transcriptFontSizeKey) private var transcriptSize = 13

    // Equal when the same lines with the same text are present, so SwiftUI can
    // skip rebuilding the committed transcript on unrelated (draft) updates.
    static func == (lhs: GroupedTranscript, rhs: GroupedTranscript) -> Bool {
        guard lhs.items.count == rhs.items.count else { return false }
        guard lhs.transcriptSize == rhs.transcriptSize else { return false }
        for (a, b) in zip(lhs.items, rhs.items)
        where a.id != b.id || a.text != b.text || a.isLive != b.isLive || a.speakerName != b.speakerName {
            return false
        }
        return true
    }

    private struct Group: Identifiable {
        let id: String
        let speaker: Speaker
        let speakerName: String?
        var lines: [TranscriptItem]
    }

    private var groups: [Group] {
        var result: [Group] = []
        for item in items {
            // Break the group when the speaker OR the resolved name changes, so
            // two people talking in turn read as two attributed bubbles.
            if let last = result.last, last.speaker == item.speaker,
               last.speakerName == item.speakerName {
                result[result.count - 1].lines.append(item)
            } else {
                result.append(Group(id: item.id, speaker: item.speaker,
                                    speakerName: item.speakerName, lines: [item]))
            }
        }
        return result
    }

    var body: some View {
        LazyVStack(spacing: 14) {
            ForEach(groups) { group in
                groupView(group).id(group.id)
            }
        }
    }

    @ViewBuilder private func groupView(_ group: Group) -> some View {
        let isYou = group.speaker == .you
        HStack {
            if isYou { Spacer(minLength: 64) }
            VStack(alignment: isYou ? .trailing : .leading, spacing: 3) {
                // Inline speaker name for identified turns (yours on the right,
                // meeting participants on the left).
                if let name = group.speakerName, !name.isEmpty {
                    Text(name)
                        .font(.system(size: max(10, CGFloat(transcriptSize) - 3), weight: .semibold))
                        .foregroundStyle(.secondary)
                        .padding(isYou ? .trailing : .leading, 14)
                        .padding(.bottom, 1)
                }
                ForEach(group.lines) { line in
                    BubbleLine(text: line.text, isYou: isYou, isLive: line.isLive,
                               size: CGFloat(transcriptSize))
                        .id(line.id)
                }
            }
            if !isYou { Spacer(minLength: 64) }
        }
    }
}

private struct BubbleLine: View {
    let text: String
    let isYou: Bool
    let isLive: Bool
    var size: CGFloat = 13

    var body: some View {
        let line = Text(text)
            .font(.system(size: size))
            .foregroundStyle(isLive ? .secondary : .primary)
            .multilineTextAlignment(isYou ? .trailing : .leading)
            .textSelection(.enabled)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        // Under Clear glass the note's panel already supplies the reading surface, so
        // an edge is enough — a filled bubble there is just a darker slab on a dark
        // panel. Tinted has no such panel scrim, so it keeps the glass fill.
        if AppAppearance.liquidGlass {
            line.overlay {
                shape.strokeBorder(Color.primary.opacity(0.18), lineWidth: 1)
            }
        } else {
            line.glassEffect(.regular, in: shape)
        }
    }

    // Each speaker's bubble is sharp on its own bottom corner (You: bottom-right,
    // Meeting: bottom-left) so it "points" toward its side; the rest is rounded.
    private var shape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: 16,
            bottomLeadingRadius: isYou ? 16 : 0,
            bottomTrailingRadius: isYou ? 0 : 16,
            topTrailingRadius: 16
        )
    }
}

private struct Caption: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
    }
}

private struct EmptyState: View {
    var body: some View {
        Color.clear
    }
}

#Preview {
    ContentView()
        .environmentObject(SessionStore())
        .environmentObject(AudioCaptureController())
        .environmentObject(AskEngine())
        .environmentObject(MeetingDetector())
}
