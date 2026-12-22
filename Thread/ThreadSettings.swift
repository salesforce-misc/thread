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

enum SettingsPane: Hashable {
    case appearance, keys, context, tasks, integration
}

/// Which Settings tab is open. The Tasks and Dictations gears set this, then
/// show the window, so the pane is already selected when it appears.
@MainActor
final class SettingsRoute: ObservableObject {
    static let shared = SettingsRoute()
    static let dictationAnchor = "settings.speechDictation"
    @Published var pane: SettingsPane = .appearance
    /// Set when the Dictations gear asks Context to show Speech Dictation.
    @Published var focusDictation = false

    func open(_ pane: SettingsPane, dictation: Bool = false) {
        focusDictation = dictation
        self.pane = pane
        NSApp.activate(ignoringOtherApps: true)
        NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil)
    }
}

/// The macOS Settings window (⌘,). The in-app Setup surface still has these
/// controls, plus Glossary and Enhance Templates.
struct ThreadSettings: View {
    @ObservedObject private var route = SettingsRoute.shared

    var body: some View {
        TabView(selection: $route.pane) {
            AppearanceSettingsPane()
                .tabItem { Label("Appearance", systemImage: "paintpalette") }
                .tag(SettingsPane.appearance)
            KeysSettingsPane()
                .tabItem { Label("Keys", systemImage: "key") }
                .tag(SettingsPane.keys)
            ContextSettingsPane()
                .tabItem { Label("Context", systemImage: "person.text.rectangle") }
                .tag(SettingsPane.context)
            TasksSettingsPane()
                .tabItem { Label("Tasks", systemImage: "checklist") }
                .tag(SettingsPane.tasks)
            StorageSettingsPane()
                .tabItem { Label("Integration", systemImage: "puzzlepiece.extension") }
                .tag(SettingsPane.integration)
        }
        .frame(width: 560, height: 640)
    }
}

private struct AppearanceSettingsPane: View {
    @AppStorage(AppAppearance.colorSchemeKey) private var appColorScheme = AppColorScheme.system
    @AppStorage(AppSettings.notchEnabledKey) private var notchEnabled = false
    @AppStorage(AppSettings.notificationStyleKey) private var notificationStyle = ""
    @AppStorage(AppSettings.transcriptFinalOnlyKey) private var finalLinesOnly = false
    @AppStorage(AppSettings.transcriptBreakLinesKey) private var breakOnPause = false
    @AppStorage(AppSettings.transcriptFontSizeKey) private var transcriptSize = 13

    var body: some View {
        Form {
            Picker("Theme", selection: $appColorScheme) {
                ForEach(AppColorScheme.allCases) { option in
                    Text(option.label).tag(option)
                }
            }
            .pickerStyle(.segmented)
            Text("Follow your Mac's light or dark setting, or keep Thread on one of them.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Stepper(value: $transcriptSize, in: 13...22, step: 3) {
                HStack {
                    Text("Transcript size")
                    Spacer()
                    Text("\(transcriptSize)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
            Text("The live transcript bubbles use this size. Speaker names stay smaller.")
                .font(.callout)
                .foregroundStyle(.secondary)
            Section("Notification") {
                NotificationStylePicker(selection: style) { choose($0) }
                Text("Meeting Starting and Meeting Detected use this. The notch hangs from the menu bar. The badge floats under it, and only on the display set as the main display.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Transcript") {
                Toggle("Finished lines only", isOn: $finalLinesOnly)
                Text("Hides the line while it is still being written. A bubble appears when the sentence is finished.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("New line on each pause", isOn: $breakOnPause)
                Text("The same person gets a new bubble each time they pause, instead of one growing paragraph.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .onChange(of: appColorScheme) { _, _ in
            AppAppearance.applyColorScheme()
        }
        .onChange(of: notchEnabled) { _, enabled in
            NotchController.shared.setEnabled(enabled)
        }
    }

    private var style: NotificationStyle {
        NotificationStyle(rawValue: notificationStyle) ?? (notchEnabled ? .notch : .badge)
    }

    private func choose(_ next: NotificationStyle) {
        notificationStyle = next.rawValue
        let enabled = next == .notch
        notchEnabled = enabled
        NotchController.shared.setEnabled(enabled)
    }
}

enum NotificationStyle: String, CaseIterable, Identifiable {
    case notch
    case badge

    var id: String { rawValue }

    var label: String {
        switch self {
        case .notch: return "Notch"
        case .badge: return "Badge"
        }
    }
}

struct NotificationStylePicker: View {
    var selection: NotificationStyle
    var choose: (NotificationStyle) -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(NotificationStyle.allCases) { style in
                Button { choose(style) } label: {
                    VStack(spacing: 8) {
                        NotificationShapePreview(style: style)
                            .foregroundStyle(.primary)
                            .tint(.primary)
                            .frame(height: 84)
                            .frame(maxWidth: .infinity)
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(
                                        selection == style ? Color.accentColor : Color.primary.opacity(0.12),
                                        lineWidth: selection == style ? 1.5 : 0.5
                                    )
                            }
                        Text(style.label)
                            .font(.callout.weight(.medium))
                            .foregroundStyle(selection == style ? Color.accentColor : .primary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .highPriorityGesture(TapGesture().onEnded { choose(style) })
                .accessibilityLabel(style.label)
                .accessibilityAddTraits(selection == style ? .isSelected : [])
            }
        }
        .padding(.vertical, 4)
    }
}

/// A sketch of the two alerts. Both cards use the notch's glass.
struct NotificationShapePreview: View {
    var style: NotificationStyle

    var body: some View {
        ZStack(alignment: style == .notch ? .top : .topTrailing) {
            Color.clear
            switch style {
            case .notch:
                notchCard
                    .padding(.top, 10)
            case .badge:
                badgeCard
                    .padding(.top, 10)
                    .padding(.trailing, 10)
            }
        }
        .allowsHitTesting(false)
    }

    private var notchCard: some View {
        let shape = UnevenRoundedRectangle(
            topLeadingRadius: 3,
            bottomLeadingRadius: 10,
            bottomTrailingRadius: 10,
            topTrailingRadius: 3,
            style: .continuous
        )
        return glass(shape) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Stand up")
                    .font(.system(size: 8, weight: .semibold))
                    .lineLimit(1)
                Text("Join")
                    .font(.system(size: 7, weight: .semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .frame(width: 78, height: 40)
    }

    private var badgeCard: some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return glass(shape) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                Text("Stand up")
                    .font(.system(size: 7, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("10:00–10:30")
                    .font(.system(size: 6))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text("Join")
                .font(.system(size: 6, weight: .semibold))
                .foregroundStyle(.primary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: Capsule())
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
        }
        .frame(width: 108, height: 28)
    }

    private func glass<S: Shape, Content: View>(_ shape: S, @ViewBuilder content: () -> Content) -> some View {
        content()
            .background {
                shape
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .glassEffect(AppAppearance.glass(), in: shape)
                    .overlay { shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.5) }
            }
    }
}

private struct TasksSettingsPane: View {
    @AppStorage(AppSettings.personalTasksEnabledKey) private var enabled = false
    @AppStorage(AppSettings.yourNamesKey) private var yourNames = ""
    @ObservedObject private var library = PersonalTaskLibrary.shared

    var body: some View {
        Form {
            Section {
                Toggle("Automatically identify personal tasks", isOn: $enabled)
                TextField("Your names", text: $yourNames, prompt: Text("James, James Barker, Jim"))
                Text("Names people may use for you. A line counts as yours when the speaker is You or one of these names, matched in full. After a meeting, Thread adds a task only when you commit to it, or someone asks you.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Task instruction") {
                TextEditor(text: $library.instruction)
                    .font(.system(size: 12))
                    .frame(minHeight: 180)
                    .onChange(of: library.instruction) { _, _ in library.save() }
                HStack {
                    Button(library.updatingInstruction ? "Updating…" : "Update prompt") {
                        library.updatePrompt()
                    }
                    .disabled(library.updatingInstruction)
                    Spacer()
                    if library.updateFailed {
                        Text("Used the insights as written.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                Text("This is what the task step reads. Update prompt rewrites it from the default rules plus the insights below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Insights") {
                if library.insights.isEmpty {
                    Text("A task you add or remove becomes an insight here. Update prompt applies the list.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(library.insights) { insight in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(insight.text)
                                    .font(.system(size: 12))
                                    .fixedSize(horizontal: false, vertical: true)
                                Text(insight.action == .removed ? "Removed · \(insight.title)" : "Added · \(insight.title)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button {
                                library.removeInsight(insight.id)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 11, weight: .semibold))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete insight")
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .onChange(of: enabled) { _, on in
            if on { library.seedInstructionIfEmpty() }
        }
    }
}

private struct KeysSettingsPane: View {
    var body: some View {
        BringYourOwnLLMSettings(chrome: .settingsForm)
    }
}

private struct ContextSettingsPane: View {
    @EnvironmentObject private var glossary: Glossary
    @AppStorage(AppSettings.yourNamesKey) private var yourNames = ""
    @AppStorage(AppSettings.sessionNamingTemplateKey)
    private var sessionNamingTemplate = AppSettings.defaultSessionNamingTemplate
    @AppStorage(AppSettings.glossaryEnabledKey) private var glossaryEnabled = true
    @AppStorage(AppSettings.meetingGlossaryEnabledKey) private var meetingGlossaryEnabled = true
    @AppStorage(AppSettings.dictationAutoFormatKey) private var autoFormat = true
    @AppStorage(AppSettings.dictationSystemAudioKey) private var dictationSystemAudio = true
    @AppStorage(AppSettings.dictationSpeakerIDKey) private var dictationSpeakerID = true
    @AppStorage(AppSettings.dictationKeepKey) private var dictationKeep = 5
    @AppStorage(AppSettings.speakerIdentificationKey)
    private var speakerRate = SpeakerIdentificationRate.standard
    @AppStorage(MeetingLanguageSetting.key) private var meetingLanguage = ""
    @AppStorage(AppSettings.catinatKey) private var catinat = false
    @State private var meetingLanguages: [(id: String, label: String)] = []
    @State private var fillerDraft = ""
    @ObservedObject private var route = SettingsRoute.shared

    private var terms: [GlossaryTerm] {
        glossary.terms.sorted {
            $0.canonical.localizedCaseInsensitiveCompare($1.canonical) == .orderedAscending
        }
    }

    private var englishDefault: Bool {
        MeetingLanguageSetting.isEnglish(meetingLanguage)
    }

    var body: some View {
        ScrollViewReader { proxy in
        Form {
            Section {
                Picker("Default Language", selection: $meetingLanguage) {
                    Text("System").tag("")
                    ForEach(meetingLanguages, id: \.id) { choice in
                        Text(choice.label).tag(choice.id)
                    }
                }
                Text("Beta. Meetings and dictation use this language. System follows your Mac. Glossary and filler words stay off when this is not English, and glossary stays off on a note with extra languages.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle(isOn: $catinat) {
                    HStack(spacing: 6) {
                        Text("Catinat Multi-Language Processing")
                        Text("Experimental")
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.45)))
                    }
                }
                Text("When a call uses more than one language, Thread keeps one recognizer’s sentence and drops the other. It does not mix the two.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } header: {
                HStack(spacing: 6) {
                    Text("Language")
                    Text("Beta")
                        .font(.caption2.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .overlay(Capsule().stroke(Color.secondary.opacity(0.45)))
                }
            }
            Section("Meeting Transcription") {
                Toggle("Use glossary", isOn: locked($meetingGlossaryEnabled))
                    .disabled(!englishDefault)
                Text("Saved names replace what was heard in the meeting transcript.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Picker("Speaker Identification", selection: $speakerRate) {
                    ForEach(SpeakerIdentificationRate.allCases) { rate in
                        Text(rate.label).tag(rate)
                    }
                }
                .pickerStyle(.menu)
                Text("Faster attaches a name sooner and can catch a short reply. It uses more of the laptop. Slower keeps the laptop lighter. A longer turn stays correct. A quick reply may keep the previous name.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Speech Dictation") {
                ShortcutSetting()
                    .id(SettingsRoute.dictationAnchor)
                Toggle("System audio", isOn: $dictationSystemAudio)
                    .listRowSeparator(.hidden)
                Text("A dictation also hears the computer. Your microphone is the line that is pasted. A loud computer keeps the other voice with it. This needs Screen Recording. Without it, dictation uses the microphone alone.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if dictationSystemAudio {
                    Toggle("Speaker identification", isOn: $dictationSpeakerID)
                        .listRowSeparator(.hidden)
                    Text("Names the other voice from the lit tile in the meeting window. It uses the rate under Meeting Transcription.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Stepper(value: Binding(
                    get: {
                        DictationHistory.steps.firstIndex(of: dictationKeep)
                            ?? DictationHistory.steps.firstIndex(of: 5)
                            ?? 1
                    },
                    set: { index in
                        let next = DictationHistory.steps[min(max(index, 0), DictationHistory.steps.count - 1)]
                        dictationKeep = next
                        DictationHistory.shared.apply(limit: next)
                    }
                ), in: 0...DictationHistory.steps.count - 1) {
                    HStack {
                        Text("Lines to keep")
                        Spacer()
                        Text("\(DictationHistory.steps.contains(dictationKeep) ? dictationKeep : 5)")
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }
                }
                Text("The Dictations page keeps this many finished lines. The oldest one drops off. Zero keeps nothing and hides Dictations.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Auto-formatting", isOn: $autoFormat)
                Text("The final line can be sentences, a bullet list, a numbered list, or a mix, in the order you said them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Use glossary", isOn: locked($glossaryEnabled))
                    .disabled(!englishDefault)
                Text("Saved names replace what was heard. A name you spell is remembered, so the next time you say it, that spelling is used.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Toggle("Remove filler words", isOn: Binding(
                    get: { englishDefault && glossary.fillersEnabled },
                    set: { glossary.setFillersEnabled($0) }
                ))
                .disabled(!englishDefault)
                Text("Dictation drops these. A meeting transcript keeps them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                FillerChipFlow(spacing: 6) {
                    ForEach(glossary.fillers, id: \.self) { word in
                        HStack(spacing: 4) {
                            Text(word)
                                .font(.system(size: 12, weight: .medium))
                            Button {
                                glossary.removeFiller(word)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8, weight: .bold))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove \(word)")
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(Color.primary.opacity(0.08)))
                    }
                }
                .disabled(!englishDefault)
                HStack(spacing: 6) {
                    TextField("Add word", text: $fillerDraft)
                        .textFieldStyle(.plain)
                        .onSubmit(addFiller)
                    Button(action: addFiller) {
                        Image(systemName: "plus")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 18, height: 18)
                            .background(Circle().fill(Color.accentColor))
                    }
                    .buttonStyle(.plain)
                    .disabled(!englishDefault || fillerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .opacity(fillerDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.35 : 1)
                    .accessibilityLabel("Add word")
                }
                .padding(.leading, 12)
                .padding(.trailing, 4)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.primary.opacity(0.06)))
                .disabled(!englishDefault)
            }
            Section("Glossary") {
                if terms.isEmpty {
                    Text("Names you spell show up here.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(terms) { term in
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(term.canonical)
                                    .font(.system(size: 13, weight: .semibold))
                                if !term.variants.isEmpty {
                                    Text("Heard as " + term.variants.joined(separator: ", "))
                                        .font(.system(size: 12))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 8)
                            Button {
                                glossary.remove(term)
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Delete \(term.canonical)")
                        }
                    }
                }
            }
            Section("Your Names") {
                TextField("e.g. James, Jim", text: $yourNames)
                Text("Names people may use for you. Thread uses them to recognize your action items and understand when a conversation refers to you.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Section("Session Naming") {
                TextField(AppSettings.defaultSessionNamingTemplate, text: $sessionNamingTemplate)
                Text("Names future sessions automatically. Use {date} and {time}; you can still rename any session later.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("Preview: \(SessionStore.sessionNamePreview(template: sessionNamingTemplate))")
                    .font(.callout)
                    .foregroundStyle(.tertiary)
            }
        }
        .formStyle(.grouped)
        .task {
            meetingLanguages = await NoteLanguages.choices().map { ($0.id, $0.label) }
        }
        .onChange(of: speakerRate) { _, _ in
            SpeakerVisionMonitor.shared.applyRate()
        }
        .onChange(of: route.focusDictation) { _, _ in scrollDictation(proxy) }
        .onChange(of: route.pane) { _, _ in scrollDictation(proxy) }
        .onAppear { scrollDictation(proxy) }
        }
    }

    private func scrollDictation(_ proxy: ScrollViewProxy) {
        guard route.focusDictation, route.pane == .context else { return }
        DispatchQueue.main.async {
            proxy.scrollTo(SettingsRoute.dictationAnchor, anchor: .top)
            route.focusDictation = false
        }
    }

    private func addFiller() {
        glossary.addFiller(fillerDraft)
        fillerDraft = ""
    }

    /// A non-English default shows the switch off and ignores changes.
    private func locked(_ stored: Binding<Bool>) -> Binding<Bool> {
        Binding(
            get: { englishDefault && stored.wrappedValue },
            set: { stored.wrappedValue = $0 }
        )
    }
}

/// Click, press a key with a modifier, and that shortcut starts and stops dictation.
struct ShortcutSetting: View {
    var showsHelp = true
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LabeledContent("Shortcut") {
                Button(recorder.buttonTitle) {
                    recorder.listening ? recorder.cancel() : recorder.begin()
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("Change dictation shortcut")
            }
            if showsHelp || recorder.listening {
                Text(recorder.listening
                     ? "Press Fn, Control, or Option, then release. Or hold one and press a key. Esc cancels."
                     : "Starts and stops dictation, including when another app is in front.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .onDisappear { recorder.cancel() }
    }
}

@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published var shortcut = DictationShortcut.current
    @Published var listening = false
    /// Modifiers held while choosing. Control alone is not a finished shortcut,
    /// but the button should show it so the press is visible.
    @Published var held = ""
    private var monitor: Any?
    private var giveUp: Task<Void, Never>?
    private var peak = NSEvent.ModifierFlags()
    private var sawKey = false

    var buttonTitle: String {
        if !listening { return shortcut.display }
        return held.isEmpty ? "Press shortcut…" : held
    }

    func begin() {
        guard !listening else { return }
        DictationNotchSession.shared.suspendHotkey()
        listening = true
        held = ""
        peak = []
        sawKey = false
        armGiveUp()
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] event in
            guard let self else { return event }
            return self.handle(event)
        }
    }

    func cancel() {
        guard listening else { return }
        stop()
        DictationNotchSession.shared.installHotkey()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard listening else { return event }
        if event.type == .flagsChanged {
            let mods = event.modifierFlags.intersection(DictationShortcut.trackedModifiers)
            Task { @MainActor in self.noteModifiers(mods) }
            return event
        }
        if event.keyCode == 53 {
            Task { @MainActor in self.cancel() }
            return nil
        }
        let mods = event.modifierFlags.intersection(DictationShortcut.trackedModifiers)
        guard !mods.isEmpty else { return event }
        sawKey = true
        let chosen = DictationShortcut(keyCode: event.keyCode, modifiers: mods, label: Self.label(for: event))
        Task { @MainActor in self.commit(chosen) }
        return nil
    }

    private func noteModifiers(_ mods: NSEvent.ModifierFlags) {
        guard listening else { return }
        held = Self.marks(mods)
        armGiveUp()
        let releasing = !peak.isEmpty && !peak.isSubset(of: mods)
        if releasing || mods.isEmpty {
            let chosen = peak
            let typed = sawKey
            peak = []
            sawKey = false
            guard !typed, !chosen.isEmpty else { return }
            commit(DictationShortcut(keyCode: DictationShortcut.modifierOnly, modifiers: chosen, label: ""))
            return
        }
        peak = mods
    }

    private func armGiveUp() {
        giveUp?.cancel()
        giveUp = Task { @MainActor in
            try? await Task.sleep(for: .seconds(4))
            guard !Task.isCancelled else { return }
            cancel()
        }
    }

    private static func marks(_ flags: NSEvent.ModifierFlags) -> String {
        var marks = ""
        if flags.contains(.control) { marks += "⌃" }
        if flags.contains(.option) { marks += "⌥" }
        if flags.contains(.shift) { marks += "⇧" }
        if flags.contains(.command) { marks += "⌘" }
        if flags.contains(.function) { marks += "fn" }
        return marks
    }

    private func commit(_ chosen: DictationShortcut) {
        guard listening else { return }
        chosen.save()
        shortcut = chosen
        stop()
        DictationNotchSession.shared.installHotkey()
    }

    private func stop() {
        listening = false
        held = ""
        peak = []
        sawKey = false
        giveUp?.cancel()
        giveUp = nil
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private static func label(for event: NSEvent) -> String {
        switch event.keyCode {
        case 49: return "Space"
        case 36: return "Return"
        case 48: return "Tab"
        case 51: return "Delete"
        case 123: return "Left"
        case 124: return "Right"
        case 125: return "Down"
        case 126: return "Up"
        default:
            let raw = event.charactersIgnoringModifiers ?? ""
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Key" : trimmed.uppercased()
        }
    }
}

/// Chips that wrap onto the next line.
private struct FillerChipFlow: Layout {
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

private struct StorageSettingsPane: View {
    @EnvironmentObject private var notesSync: NotesSyncController
    @EnvironmentObject private var store: SessionStore
    @EnvironmentObject private var capture: AudioCaptureController
    @AppStorage(AppSettings.notesSyncEnabledKey) private var notesSyncEnabled = false
    @AppStorage(AppSettings.notesSyncAccountKey) private var notesSyncAccount = NotesAccount.iCloud.rawValue

    var body: some View {
        Form {
            AppleCalendarSettingsPane()
            Section("Apple Notes") {
                Toggle("Copy to Notes", isOn: $notesSyncEnabled)
                Text("Thread copies a session into a Thread folder in Notes so you can read it on your phone. Notes is a viewer. The next copy replaces anything typed there. Checkboxes need Full Disk Access.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if notesSyncEnabled {
                Section("Folder") {
                    Picker("Location", selection: $notesSyncAccount) {
                        Text(NotesAccount.iCloud.label).tag(NotesAccount.iCloud.rawValue)
                        Text(NotesAccount.onMyMac.label).tag(NotesAccount.onMyMac.rawValue)
                    }
                    .onChange(of: notesSyncAccount) { _, _ in
                        notesSync.accountChanged()
                    }
                    if notesSync.folderReady {
                        Label("Folder ready", systemImage: "checkmark.circle.fill")
                    } else {
                        Button(notesSync.isBusy ? "Creating…" : "Create Folder") {
                            notesSync.ensureFolder(account: notesSyncAccount,
                                                   store: store,
                                                   isRecording: capture.isActive)
                        }
                        .disabled(notesSync.isBusy)
                    }
                    if let error = notesSync.lastError {
                        Text(error)
                            .foregroundStyle(.red)
                    }
                }
            }
            SlackSettingsPane()
        }
        .formStyle(.grouped)
    }
}

