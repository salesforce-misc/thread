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

import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Speech
import SwiftUI

/// First launch, one page. Welcome, access, appearance, language, and optional
/// Calendar and Slack. The button at the bottom opens a real note.
struct OnboardingFlow: View {
    let name: String
    let onOpenNote: () -> Void

    private static let source = URL(string: "https://github.com/salesforce-misc/thread")!

    private struct AccessState {
        var microphone = false
        var speech = false
        var screen = false
        var accessibility = false
    }

    /// Chrome’s Apple Events switch cannot be read. The person checks it.
    @AppStorage("thread.onboarding.chromeEvents") private var chromeEventsChecked = false
    /// Dictation into another app cannot be confirmed. The person checks it.
    @AppStorage("thread.onboarding.dictationChecked") private var dictationChecked = false
    @State private var access = AccessState()
    @State private var languages: [NoteLanguages.Choice] = []
    @AppStorage(AppSettings.notificationStyleKey) private var notificationStyle = ""
    @AppStorage(AppSettings.notchEnabledKey) private var notchEnabled = false
    @AppStorage(MeetingLanguageSetting.key) private var meetingLanguage = ""
    @AppStorage(SlackMCP.clientIDKey) private var slackClientID = ""
    @ObservedObject private var calendar = AppleCalendarController.shared
    @ObservedObject private var slack = SlackMCPController.shared

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 28) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Welcome to Thread")
                                .font(.system(size: 28, weight: .bold))
                            welcomeIntro
                                .font(.system(size: 13))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(width: max(geo.size.width * 0.8, 280), alignment: .leading)

                        settingsSection(
                            "Access",
                            detail: "Thread needs these to hear a call, write it down, and name who is speaking. You can open a note if one is still off."
                        ) {
                            accessStep
                        }
                        settingsStep
                    }
                    .padding(.leading, 32)
                    .padding(.trailing, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 12)
                }
                footer
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .clippedToDetailPanel()
        .detailPanelBackground()
        .navigationTitle("")
        .task { await watchAccess() }
        .task { languages = await NoteLanguages.choices() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            access = Self.readAccess()
            calendar.refreshAccess()
        }
    }

    /// One paragraph. The source link sits in the sentence instead of a second block.
    private var welcomeIntro: Text {
        var lead = AttributedString("Hi \(name). Thread is a private meeting notepad built for the Mac. It listens to a call, writes the transcript, and keeps the note on this Mac. Speech, notes, and summaries use the Mac’s own tools. Nothing leaves this Mac unless you turn on your own keys. Thread is open source. The code is on ")
        lead.foregroundColor = .secondary
        var link = AttributedString("GitHub")
        link.link = Self.source
        link.underlineStyle = .single
        link.foregroundColor = Color(nsColor: .linkColor)
        var tail = AttributedString(". You can read it, build it, and suggest a change.")
        tail.foregroundColor = .secondary
        return Text(lead + link + tail)
    }

    private var dictationStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            taskLine {
                Button {
                    dictationChecked.toggle()
                } label: {
                    taskMark(checked: dictationChecked)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dictation tried")
                .accessibilityValue(dictationChecked ? "Checked" : "Not checked")
                .accessibilityAddTraits(dictationChecked ? .isSelected : [])
            } label: {
                Text("Click into any app and try this once. Press the shortcut, say a sentence, and press it again. The line is pasted where you were typing. Check this once you have.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ShortcutSetting(showsHelp: false)
                .padding(.horizontal, 14)
        }
    }

    private var settingsStep: some View {
        VStack(alignment: .leading, spacing: 22) {
            settingsSection(
                "Appearance",
                detail: "Meeting Starting and Meeting Detected use this. The badge floats at the top right of the main display. The notch hangs from the menu bar."
            ) {
                appearanceStep
            }
            settingsSection(
                "Language",
                detail: "Meetings and dictation use this language. Glossary and filler words stay off when it is not English. Saved terms stay stored."
            ) {
                languageStep
            }
            settingsSection("Dictation", detail: "") {
                dictationStep
            }
            settingsSection("Calendar", detail: "") {
                calendarStep
            }
            settingsSection(
                "Integration",
                detail: "Optional. Connect Slack here, or leave it for later."
            ) {
                integrationStep
            }
        }
    }

    private func settingsSection<Content: View>(_ title: String, detail: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.primary)
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 14)
            if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14)
            }
            content()
        }
    }

    private var accessStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            accessRow(symbol: "mic", title: "Microphone",
                      detail: "Your side of a call, and dictation.",
                      allowed: access.microphone, allow: allowMicrophone)
            accessDivider
            accessRow(symbol: "text.bubble", title: "Speech Recognition",
                      detail: "Turns speech into words.",
                      allowed: access.speech, allow: allowSpeech)
            accessDivider
            accessRow(symbol: "display", title: "Screen Recording",
                      detail: "Meeting audio from the call.",
                      allowed: access.screen, allow: allowScreen)
            accessDivider
            accessRow(symbol: "accessibility", title: "Accessibility",
                      detail: "Speaker names, mute, and pasting a dictated line.",
                      allowed: access.accessibility, allow: allowAccessibility)
            accessDivider
            chromeRow
        }
    }

    /// Speaker names in Chrome need a switch Thread cannot read or turn on.
    private var chromeRow: some View {
        taskLine {
            Button {
                chromeEventsChecked.toggle()
            } label: {
                taskMark(checked: chromeEventsChecked)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Speaker names in Chrome")
            .accessibilityValue(chromeEventsChecked ? "Checked" : "Not checked")
            .accessibilityAddTraits(chromeEventsChecked ? .isSelected : [])
        } label: {
            taskLabel(symbol: "globe", title: "Speaker names",
                      detail: "In Chrome, turn on View → Developer → Allow JavaScript from Apple Events. Check this once you have.")
        }
    }

    private var accessDivider: some View {
        Rectangle()
            .fill(.primary.opacity(0.12))
            .frame(height: 1)
            .padding(.leading, 48)
    }

    private func accessRow(symbol: String, title: String, detail: String,
                           allowed: Bool, allow: @escaping () -> Void) -> some View {
        taskLine {
            if allowed {
                taskMark(checked: true)
                    .accessibilityLabel("\(title) allowed")
            } else {
                Button("Allow", action: allow)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("Allow \(title)")
            }
        } label: {
            taskLabel(symbol: symbol, title: title, detail: detail)
        }
    }

    /// One task row. The mark stays in a fixed column on the right.
    private func taskLine<Mark: View, Label: View>(@ViewBuilder mark: () -> Mark, @ViewBuilder label: () -> Label) -> some View {
        HStack(alignment: .center, spacing: 12) {
            label()
                .frame(maxWidth: .infinity, alignment: .leading)
            mark()
                .frame(minWidth: 22, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func taskLabel(symbol: String, title: String, detail: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: symbol)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 22, height: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func taskMark(checked: Bool) -> some View {
        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 16))
            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
            .frame(width: 22, height: 22)
    }

    private var appearanceStep: some View {
        NotificationStylePicker(selection: notificationChoice) { choose($0) }
            .padding(.horizontal, 14)
    }

    private var notificationChoice: NotificationStyle {
        NotificationStyle(rawValue: notificationStyle) ?? (notchEnabled ? .notch : .badge)
    }

    private func choose(_ next: NotificationStyle) {
        notificationStyle = next.rawValue
        notchEnabled = next == .notch
        NotchController.shared.setEnabled(next == .notch)
    }

    private var languageStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            if languages.isEmpty {
                Text("Loading languages…")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            } else {
                Picker("Default language", selection: $meetingLanguage) {
                    Text("System").tag("")
                    ForEach(languages) { choice in
                        Text(choice.label).tag(choice.id)
                    }
                }
                .pickerStyle(.menu)
                .frame(maxWidth: 360, alignment: .leading)
            }
        }
        .padding(.horizontal, 14)
    }

    /// EventKit. The circle is the connection: on reads today’s Apple Calendar events.
    private var calendarStep: some View {
        VStack(alignment: .leading, spacing: 0) {
            taskLine {
                Button {
                    if calendar.isConnected {
                        calendar.disconnect()
                    } else {
                        calendar.connect()
                    }
                } label: {
                    taskMark(checked: calendar.isConnected)
                }
                .buttonStyle(.plain)
                .disabled(calendar.isBusy)
                .accessibilityLabel("Connect your calendar")
                .accessibilityValue(calendar.isConnected ? "Checked" : "Not checked")
                .accessibilityAddTraits(calendar.isConnected ? .isSelected : [])
            } label: {
                Text("Connect your calendar. Thread reads today’s events from Apple Calendar on this Mac. It does not save them.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = calendar.lastError, !calendar.isConnected {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 14)
            }
        }
    }

    private var integrationStep: some View {
        slackRow
            .padding(.horizontal, 14)
    }

    private var slackRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Slack")
                .font(.system(size: 13, weight: .semibold))
            if let connected = slack.connectedLabel {
                Label(connected, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Color.accentColor)
            } else {
                slackSteps
                    .font(.system(size: 12))
                    .fixedSize(horizontal: false, vertical: true)
                SecureField("Client ID", text: $slackClientID)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 360)
                Button(slack.isBusy ? "Waiting for Slack…" : "Authenticate") {
                    authenticateSlack()
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .disabled(slack.isBusy || slackClientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if let error = slack.lastError {
                Text(error)
                    .font(.system(size: 12))
                    .foregroundStyle(.red)
            }
        }
    }

    private var slackSteps: Text {
        var lead = AttributedString("Paste the client id from your Slack app. Use ")
        lead.foregroundColor = .secondary
        var steps = AttributedString("these steps")
        steps.link = URL(string: "https://docs.slack.dev/ai/slack-mcp-server/connect-to-harnesses")
        steps.underlineStyle = .single
        steps.foregroundColor = Color(nsColor: .linkColor)
        var tail = AttributedString(". Add this redirect: \(SlackMCP.redirectURI)")
        tail.foregroundColor = .secondary
        return Text(lead + steps + tail)
    }

    private func authenticateSlack() {
        let id = slackClientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, !slack.isBusy else { return }
        UserDefaults.standard.set(true, forKey: SlackMCP.enabledKey)
        slack.start(clientID: id)
    }

    private var footer: some View {
        HStack {
            Spacer()
            Button("Open a note", action: onOpenNote)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(.horizontal, 32)
        .padding(.bottom, 20)
        .padding(.top, 8)
    }

    private func watchAccess() async {
        while !Task.isCancelled {
            access = Self.readAccess()
            try? await Task.sleep(for: .seconds(1))
        }
    }

    private static func readAccess() -> AccessState {
        AccessState(
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            speech: SFSpeechRecognizer.authorizationStatus() == .authorized,
            screen: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted()
        )
    }

    private func allowMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            access = Self.readAccess()
        case .notDetermined:
            Task {
                _ = await AVCaptureDevice.requestAccess(for: .audio)
                access = Self.readAccess()
            }
        default:
            openPrivacy("Privacy_Microphone")
        }
    }

    private func allowSpeech() {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            access = Self.readAccess()
        case .notDetermined:
            SFSpeechRecognizer.requestAuthorization { _ in
                Task { @MainActor in
                    access = Self.readAccess()
                }
            }
        default:
            openPrivacy("Privacy_SpeechRecognition")
        }
    }

    private func allowScreen() {
        if !CGPreflightScreenCaptureAccess() {
            _ = CGRequestScreenCaptureAccess()
        }
        access = Self.readAccess()
    }

    private func allowAccessibility() {
        guard !AXIsProcessTrusted() else {
            access = Self.readAccess()
            return
        }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
        access = Self.readAccess()
    }

    private func openPrivacy(_ anchor: String) {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(anchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(anchor)",
        ]
        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            if NSWorkspace.shared.open(url) { return }
        }
    }
}
