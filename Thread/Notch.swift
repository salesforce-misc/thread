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
import Combine

/// Layout constants for the notch band and its expanded chat panel.
enum NotchMetrics {
    /// How far the band reaches left and right beyond the physical notch when
    /// idle: narrow, just the mic and a notepad button in the ears.
    static let sidePadding: CGFloat = 52
    /// Wider ears while recording, so the running timer fits on the left and the
    /// notepad + chat pair fits on the right without crowding the notch.
    static let recordingSidePadding: CGFloat = 86
    /// How far the band drops below the notch when collapsed — the visible strip.
    static let drop: CGFloat = 14
    /// One streaming line under the camera. A little deeper than the idle strip.
    static let dictationShelf: CGFloat = 32
    /// Radius of the band's two bottom corners.
    static let bottomRadius: CGFloat = 16
    /// Width of the expanded chat panel.
    static let expandedWidth: CGFloat = 560
    /// Height of just the input row below the control row (before an answer).
    static let chatInputHeight: CGFloat = 72
    /// Height of the chat body once an answer is streaming in.
    static let chatBodyHeight: CGFloat = 240
    /// Height of the recording-consent body below the control row.
    static let consentBodyHeight: CGFloat = 226
    /// Icon, title, and the two consent-style buttons.
    static let meetingPromptHeight: CGFloat = 118
    /// Title, one description line, and Join / Not Now.
    static let startingBodyHeight: CGFloat = 132
    /// Fallback size for Macs without a physical notch: a centered top pill.
    static let fallbackWidth: CGFloat = 200
    static let fallbackHeight: CGFloat = 34
}

/// Physical notch geometry of the built-in display, mirrored from Gradient's
/// native overlay: the width is the gap between the two auxiliary top areas and
/// the height is the top safe-area inset. Falls back to a centered pill on Macs
/// without a notch.
struct NotchGeometry {
    let screen: NSScreen
    let width: CGFloat
    let height: CGFloat
    let hasNotch: Bool

    static func current() -> NotchGeometry? {
        let notched = NSScreen.screens.first { $0.safeAreaInsets.top > 0 }
        guard let screen = notched ?? NSScreen.main else { return nil }

        let insetTop = screen.safeAreaInsets.top
        var width: CGFloat = 0
        if let left = screen.auxiliaryTopLeftArea,
           let right = screen.auxiliaryTopRightArea,
           left.width > 0, right.width > 0 {
            width = right.minX - left.maxX
        }

        let hasNotch = insetTop > 0 && width > 0
        if hasNotch {
            return NotchGeometry(screen: screen, width: width,
                                 height: insetTop, hasNotch: true)
        }
        return NotchGeometry(screen: screen,
                             width: NotchMetrics.fallbackWidth,
                             height: NotchMetrics.fallbackHeight,
                             hasNotch: false)
    }
}

/// The band shape: a rounded-bottom rectangle whose top edge sits flush with the
/// screen so it merges with the physical notch. Mirrors the bottom-rounded path
/// from Gradient's `native_overlay.mm`.
/// Wide along the screen edge, then a concave flare into a narrower body.
/// Bottom corners stay the ordinary outward round. `topRadius` is the wing depth.
struct NotchShape: Shape {
    var topRadius: CGFloat = 12
    var bottomRadius: CGFloat = NotchMetrics.bottomRadius

    var animatableData: AnimatablePair<CGFloat, CGFloat> {
        get { AnimatablePair(topRadius, bottomRadius) }
        set {
            topRadius = newValue.first
            bottomRadius = newValue.second
        }
    }

    /// Resting band, including while recording. Taller panels use a slightly deeper wing.
    /// Dictation keeps the resting wing so the shelf only grows by one line.
    static func wingRadius(for mode: NotchMode) -> CGFloat {
        switch mode {
        case .collapsed, .dictation: return 12
        case .consent, .meeting, .chatInput, .chatAnswer: return 16
        }
    }

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 1, rect.height > 1 else { return path }

        let tr = min(max(topRadius, 0), rect.width / 2, rect.height)
        let br = min(max(bottomRadius, 0), max(0, (rect.width - tr * 2) / 2), max(0, rect.height - tr))
        // Quarter-circle cubic, a little tighter than a pure circle.
        let k: CGFloat = 0.45

        let bodyLeft = rect.minX + tr
        let bodyRight = rect.maxX - tr

        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))

        path.addCurve(
            to: CGPoint(x: bodyRight, y: rect.minY + tr),
            control1: CGPoint(x: rect.maxX - tr * k, y: rect.minY),
            control2: CGPoint(x: bodyRight, y: rect.minY + tr * (1 - k))
        )
        path.addLine(to: CGPoint(x: bodyRight, y: rect.maxY - br))

        path.addCurve(
            to: CGPoint(x: bodyRight - br, y: rect.maxY),
            control1: CGPoint(x: bodyRight, y: rect.maxY - br * (1 - k)),
            control2: CGPoint(x: bodyRight - br * (1 - k), y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: bodyLeft + br, y: rect.maxY))

        path.addCurve(
            to: CGPoint(x: bodyLeft, y: rect.maxY - br),
            control1: CGPoint(x: bodyLeft + br * (1 - k), y: rect.maxY),
            control2: CGPoint(x: bodyLeft, y: rect.maxY - br * (1 - k))
        )
        path.addLine(to: CGPoint(x: bodyLeft, y: rect.minY + tr))

        path.addCurve(
            to: CGPoint(x: rect.minX, y: rect.minY),
            control1: CGPoint(x: bodyLeft, y: rect.minY + tr * (1 - k)),
            control2: CGPoint(x: rect.minX + tr * k, y: rect.minY)
        )
        path.closeSubpath()
        return path
    }
}

/// What the notch is currently showing. One published value drives both the panel
/// size and which content the view builds.
struct DictationVersion: Identifiable, Equatable {
    var id: String
    var label: String
    var text: String
}

enum NotchMode: Equatable {
    case collapsed          // just the two controls in the ears
    case consent            // recording consent, before capture starts
    case meeting(MeetingNotchPrompt)
    case chatInput          // narrow input, no question asked yet
    case chatAnswer         // widened panel with the question bubble + answer
    case dictation          // one streaming line, ears empty
}

/// A meeting prompt dropped from the notch. The primary action differs; the
/// layout matches recording consent.
enum MeetingNotchPrompt: Equatable {
    case detected
    case starting
    case ended

    var title: String {
        switch self {
        case .detected: return "Meeting Detected"
        case .starting: return "Meeting Starting"
        case .ended: return "Meeting End Detected"
        }
    }

    var primaryTitle: String {
        switch self {
        case .detected, .starting: return "Transcribe"
        case .ended: return "End & Summarize"
        }
    }

    var showsConsent: Bool {
        switch self {
        case .detected: return true
        case .starting, .ended: return false
        }
    }
}

/// Shared state for the notch overlay: live app references it drives (recording
/// toggle, note-scoped chat) plus the ephemeral chat UI that clears on collapse.
@MainActor
final class NotchModel: ObservableObject {
    /// Bumped by the notch's record button to stop an active recording; observed
    /// by `ContentView` so stop runs through the same path as the toolbar button.
    @Published var recordToggleTick = 0
    /// Bumped when the user confirms consent in the notch; `ContentView` observes
    /// it and starts capture (mirroring `confirmRecordingStart`).
    @Published var confirmRecordTick = 0
    @Published var mode: NotchMode = .collapsed
    /// Set when consent is confirmed, before capture reports active, so the
    /// window uses the recording shelf instead of the idle sliver.
    var preferRecordingShelf = false
    @Published var query = ""
    /// The question actually sent, shown as a right-aligned bubble above the answer.
    @Published var submittedQuery = ""
    @Published var answer = ""
    @Published var errorText: String?
    @Published var isAnswering = false
    /// Why the last recording start failed, shown on the consent panel.
    @Published var failureNote: String?
    /// Set by the notepad button while a recording is running. The window
    /// opens that note on the transcript.
    @Published var revealRecordingNote = false
    /// Google Meet or Zoom, for the meeting prompt icon.
    @Published var meetingIcon = "GoogleMeet"
    /// Calendar event title for Meeting Starting.
    @Published var startingTitle = ""
    /// The event's description, when the invite has one.
    @Published var startingDetail = ""
    /// The event's Meet, Zoom, or Teams link.
    var startingJoinURL: URL?
    /// Join was pressed. The consent card still records into this event.
    var joinedFromCalendar = false
    /// The badge has opened into the consent card.
    @Published var badgeShowsConsent = false
    /// Title and time shown on the badge.
    @Published var badgeTitle = ""
    var badgeStart: Date?
    var badgeEnd: Date?
    /// Opens the calendar event, then shows the consent card. Recording waits
    /// for that card.
    var onQuietDetection: (() -> Void)?
    /// Consent after Join. The app creates the named note and records into it.
    var onStartScheduledMeeting: (() -> Void)?

    func joinStartingMeeting() {
        guard let url = startingJoinURL else { return }
        onQuietDetection?()
        joinedFromCalendar = true
        badgeShowsConsent = true
        failureNote = nil
        // Join is the only action on Meeting Starting. Consent is the next card,
        // and Start is what begins the transcription.
        mode = .consent
        NSWorkspace.shared.open(url)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.joinedFromCalendar, self.mode == .consent else { return }
            self.mode = .consent
        }
    }

    /// Meeting Detected on the badge. The card grows into consent.
    func showBadgeConsent() {
        badgeShowsConsent = true
    }
    /// Dev dictation. The line is the partial transcript; listening is true
    /// until the shortcut stops and the finished line is left up to read.
    @Published var dictationLine = ""
    @Published var dictationListening = false
    /// True after the shortcut stops, while the last cleanup runs.
    @Published var dictationCleaning = false
    /// Live microphone level for the dictation pill, 0...1.
    @Published var dictationLevel: CGFloat = 0
    /// Raw transcript, then each rewrite, so a copy keeps every version.
    @Published var dictationVersions: [DictationVersion] = []

    // Injected from ContentView once its stores exist.
    var capture: AudioCaptureController?
    var engine: AskEngine?
    var store: SessionStore?

    /// Where the notch keys its conversation when no meeting is live yet, so the
    /// model still gets a real, coherent note rather than a throwaway path (which
    /// left the task tools pointed at a nonexistent file and derailed the answer).
    private static let draftKey = URL(fileURLWithPath: "/thread/notch/draft")
    /// The key used for the turn in flight, remembered so collapse can forget it.
    private var conversationKey: URL?
    private var askTask: Task<Void, Never>?

    /// Record button tapped: stop if recording, otherwise ask for consent first.
    func recordTapped(isRecording: Bool) {
        if isRecording {
            stopRecording()
        } else {
            mode = .consent
        }
    }

    /// Stops the live recording. Prefer the window path so `ContentView` stays
    /// coordinated; when the window is closed, drive capture directly so the notch
    /// still works while recording continues headless.
    private func stopRecording() {
        if NotchController.shared.noteWindowIsKey {
            recordToggleTick &+= 1
        } else if capture?.isActive == true {
            capture?.stop()
            if NotchController.shared.hasMainWindow { recordToggleTick &+= 1 }
        }
    }

    /// Meeting Detected → the same consent screen a manual record uses.
    func transcribeDetectedMeeting() {
        mode = .consent
    }

    /// Meeting End Detected → stop, when a recording is running.
    func endDetectedMeeting() {
        stopActiveRecording()
        dismiss()
    }

    private func stopActiveRecording() {
        if NotchController.shared.hasMainWindow {
            if capture?.isActive == true { recordToggleTick &+= 1 }
        } else if capture?.isActive == true {
            capture?.stop()
        }
    }

    /// Consent confirmed in the notch — start capture and collapse back to the band.
    /// If the note window is not the key window, start here. The window may still
    /// exist in the background, and waiting for it is how a tap can do nothing.
    func confirmConsent() {
        failureNote = nil
        let fromCalendar = joinedFromCalendar
        joinedFromCalendar = false
        preferRecordingShelf = true
        NotchController.shared.snapToRecordingShelf()
        mode = .collapsed
        if fromCalendar {
            onStartScheduledMeeting?()
            return
        }
        if !NotchController.shared.noteWindowIsKey {
            capture?.appendTarget = nil
            capture?.appendBaseTranscript = nil
            // The open window starts on the next tick, after the note's languages
            // are applied. Starting here as well built a second set of recognizers.
            if !NotchController.shared.hasMainWindow {
                capture?.start()
            }
        }
        if NotchController.shared.noteWindowIsKey || NotchController.shared.hasMainWindow {
            confirmRecordTick &+= 1
        }
    }

    func openChat() {
        answer = ""
        errorText = nil
        query = ""
        submittedQuery = ""
        mode = .chatInput
    }

    /// Called when a meeting prompt is closed, including when the note window
    /// comes forward and the notch is put away. The detector remembers the room.
    var onMeetingDismissed: (() -> Void)?

    /// Collapses the notch from any mode and clears the ephemeral chat state. The
    /// model's memory goes with it: a live meeting keeps its own thread, but a
    /// draft conversation the notch started is forgotten so nothing lingers.
    func dismiss() {
        let wasMeeting: Bool
        if case .meeting = mode { wasMeeting = true } else { wasMeeting = false }
        askTask?.cancel()
        askTask = nil
        if conversationKey == Self.draftKey { engine?.forgetNoteConversation(Self.draftKey) }
        conversationKey = nil
        query = ""
        submittedQuery = ""
        answer = ""
        errorText = nil
        isAnswering = false
        failureNote = nil
        joinedFromCalendar = false
        badgeShowsConsent = false
        let wasDictation = mode == .dictation
        mode = .collapsed
        if wasMeeting { onMeetingDismissed?() }
        if wasDictation { DictationNotchSession.shared.halt() }
    }

    func submit() {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let engine, let capture else { return }
        // Scope to the live meeting note when there is one — real title, notes,
        // transcript and tasks — else a stable draft note, never a random path.
        let key = store?.liveURL ?? Self.draftKey
        conversationKey = key
        let evidence = Self.evidence(from: capture)

        answer = ""
        errorText = nil
        isAnswering = true
        submittedQuery = text
        query = ""
        mode = .chatAnswer
        askTask?.cancel()
        askTask = Task { @MainActor [weak self] in
            for await event in engine.askNote(text, note: key, evidence: evidence) {
                guard let self, !Task.isCancelled else { break }
                switch event {
                case .answer(let partial): self.answer = partial
                case .failed(let message): self.errorText = message
                case .sources: break
                }
            }
            self?.isAnswering = false
        }
    }

    /// Assembles the note-scoped evidence exactly like the in-app mid-meeting Ask
    /// bar: this meeting's transcript, its typed notes, and the sentence in flight.
    static func evidence(from capture: AudioCaptureController) -> AskEngine.NoteEvidence {
        let transcript = capture.entries
            .map { entry -> String in
                if let name = entry.speakerName,
                   !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return "\(name): \(entry.text)"
                }
                return "\(entry.speaker.rawValue): \(entry.text)"
            }
            .joined(separator: "\n")

        var pending: [String] = []
        if !capture.youVolatile.isEmpty {
            pending.append("\(capture.localUserName ?? "You"): \(capture.youVolatile)")
        }
        if !capture.meetingVolatile.isEmpty {
            pending.append("\(capture.meetingVolatileSpeaker ?? "Meeting"): \(capture.meetingVolatile)")
        }
        if !capture.youPeerVolatile.isEmpty {
            pending.append("\(capture.youPeerName ?? "Extra"): \(capture.youPeerVolatile)")
        }
        if !capture.meetingPeerVolatile.isEmpty {
            pending.append("\(capture.meetingPeerName ?? "Extra"): \(capture.meetingPeerVolatile)")
        }
        for phase in capture.youPhases {
            let name = phase.speakerName ?? capture.localUserName ?? "You"
            pending.append("\(name): \(phase.title)")
        }
        for phase in capture.meetingPhases {
            pending.append("\(phase.speakerName ?? "Meeting"): \(phase.title)")
        }

        return AskEngine.NoteEvidence(
            title: "This meeting",
            notes: capture.notes,
            transcript: transcript,
            pending: capture.isActive ? pending.joined(separator: "\n") : "",
            isRecording: capture.isActive)
    }
}

/// A borderless panel that can take keyboard focus for the chat field without
/// activating the app, so typing works but Zoom/Meet keeps the foreground.
final class NotchPanel: NSPanel {
    /// The only size this window is allowed to be. Layout from the meeting card
    /// keeps trying to grow it back; those calls are pinned to this size.
    var lockedSize: NSSize?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func animationResizeTime(_ newFrame: NSRect) -> TimeInterval { 0 }

    override func setFrame(_ frameRect: NSRect, display displayFlag: Bool, animate: Bool) {
        var frame = frameRect
        if let lockedSize {
            frame.size = lockedSize
            frame.origin.x = frameRect.midX - lockedSize.width / 2
            frame.origin.y = frameRect.maxY - lockedSize.height
        }
        super.setFrame(frame, display: displayFlag, animate: false)
    }

    override func setContentSize(_ size: NSSize) {
        super.setContentSize(lockedSize ?? size)
    }
}

/// The recording control in the left "ear": mirrors the toolbar `RecordButton`'s
/// glyphs (animated red waveform while recording, accent mic when idle) and adds a
/// running timer.
private struct NotchRecordButton: View {
    @ObservedObject var capture: AudioCaptureController
    let toggle: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 6) {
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
                .frame(width: 26, height: 26)
                .background { if scheme == .dark { Circle().fill(.white.opacity(0.75)) } }

                if capture.isActive, let started = capture.startedAt {
                    Text(started, style: .timer)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(.primary)
                        .monospacedDigit()
                        // A new session is a new clock. Without this identity the
                        // timer keeps counting from the previous recording.
                        .id(started)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(capture.isActive ? "Stop" : "Start")
    }
}

/// The chat control in the right "ear", shown only while recording: opens/closes
/// the note-scoped Ask panel using the app's "Ask AI" `message` glyph.
private struct NotchChatButton: View {
    let isOpen: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            Image(systemName: isOpen ? "xmark" : "message")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isOpen ? .secondary : .primary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(isOpen ? "Close" : "Ask AI")
    }
}

/// The right "ear" control when idle: brings the main Thread window to the front.
private struct NotchNotepadButton: View {
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Image(systemName: "note.text")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary)
                .frame(width: 26, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open Thread")
    }
}

private extension View {
    /// Insets the body onto a rounded panel drawn over the notch's outer liquid
    /// band. The blur lives here — the same clear desktop frost the main app's
    /// `pageGlassBackground` uses — so the inner panel reads as transparent glass
    /// rather than a flat sheet, while the outer band stays a clean liquid outline.
    @ViewBuilder
    func notchInnerPanel() -> some View {
        let radius = DetailPanel.radius
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        background {
            Group {
                if AppAppearance.liquidGlass {
                    VisualEffectView(material: .underWindowBackground)
                        .opacity(0.7)
                        .glassEffect(.clear, in: .rect(cornerRadius: radius))
                } else {
                    VisualEffectView(material: .sidebar)
                        .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.68))
                }
            }
            .clipShape(shape)
            .overlay { shape.strokeBorder(.primary.opacity(0.10), lineWidth: 0.5) }
            .padding(EdgeInsets(top: 4, leading: 8, bottom: 8, trailing: 8))
        }
    }
}

/// The SwiftUI content hosted inside the overlay window.
struct NotchView: View {
    let geometry: NotchGeometry
    @ObservedObject var capture: AudioCaptureController
    @ObservedObject var model: NotchModel
    @FocusState private var chatFocused: Bool

    static func compactSize(for geo: NotchGeometry, recording: Bool) -> CGSize {
        let pad = recording ? NotchMetrics.recordingSidePadding : NotchMetrics.sidePadding
        return CGSize(width: geo.width + pad * 2,
                      height: geo.height + NotchMetrics.drop)
    }

    /// Chat open, no answer yet: only drops down for the input — same width as the
    /// recording band (chat only opens mid-recording), so opening it doesn't widen.
    static func inputSize(for geo: NotchGeometry) -> CGSize {
        CGSize(width: compactSize(for: geo, recording: true).width,
               height: geo.height + NotchMetrics.chatInputHeight)
    }

    /// Chat open with an answer streaming in: the full panel.
    static func answerSize(for geo: NotchGeometry) -> CGSize {
        CGSize(width: NotchMetrics.expandedWidth,
               height: geo.height + NotchMetrics.chatBodyHeight)
    }

    /// Recording consent panel.
    static func consentSize(for geo: NotchGeometry) -> CGSize {
        CGSize(width: NotchMetrics.expandedWidth,
               height: geo.height + NotchMetrics.consentBodyHeight)
    }

    static func meetingPromptSize(for geo: NotchGeometry) -> CGSize {
        CGSize(width: NotchMetrics.expandedWidth,
               height: geo.height + NotchMetrics.meetingPromptHeight)
    }

    /// Resting shelf. A pixel at the top, so a real prompt can grow downward.
    static func sliverSize(for geo: NotchGeometry) -> CGSize {
        CGSize(width: max(geo.width, NotchMetrics.fallbackWidth), height: 1)
    }

    static func size(for mode: NotchMode, geometry geo: NotchGeometry,
                     recording: Bool, sliver: Bool = false) -> CGSize {
        if sliver {
            return sliverSize(for: geo)
        }
        let body: CGSize
        switch mode {
        case .collapsed: body = compactSize(for: geo, recording: recording)
        case .consent: body = consentSize(for: geo)
        case .meeting(let prompt):
            let height: CGFloat
            if prompt.showsConsent {
                height = NotchMetrics.consentBodyHeight + 36
            } else if prompt == .starting {
                height = NotchMetrics.startingBodyHeight
            } else {
                height = NotchMetrics.meetingPromptHeight
            }
            // End is just an icon, a title, and two short buttons.
            let width: CGFloat = prompt == .ended ? 420 : NotchMetrics.expandedWidth
            body = CGSize(width: width, height: geo.height + height)
        case .chatInput: body = inputSize(for: geo)
        case .chatAnswer: body = answerSize(for: geo)
        case .dictation:
            body = CGSize(width: geo.width + NotchMetrics.sidePadding * 2,
                          height: geo.height + NotchMetrics.dictationShelf)
        }
        // Wings sit outside the previous rectangle. The body stays the old width.
        let wing = NotchShape.wingRadius(for: mode)
        return CGSize(width: body.width + wing * 2, height: body.height)
    }

    var body: some View {
        let shape = NotchShape(topRadius: NotchShape.wingRadius(for: model.mode))
        let scrim = AppAppearance.liquidGlass ? 0.22 : 0.42
        VStack(spacing: 0) {
            // Collapsed, the controls center in the whole visible strip (notch +
            // drop) so they sit mid-band rather than riding up in the notch itself.
            // Expanded, the row stays at notch height so the panel sits right below.
            if model.mode == .dictation {
                dictationBand
            } else {
                controlRow
                    .frame(height: model.mode == .collapsed
                           ? geometry.height + NotchMetrics.drop
                           : geometry.height)
            }
            switch model.mode {
            case .collapsed, .dictation:
                EmptyView()
            case .consent:
                consentBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .meeting(let prompt):
                meetingPromptBody(prompt)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .chatInput:
                // Input only: the liquid-glass pill floats on the band — no inner
                // panel behind it, so there's no dark frosted slab around the field.
                chatBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            case .chatAnswer:
                chatBody
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .padding(.horizontal, shape.topRadius)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background {
            // The whole notch is the blurred surface. Chat sits on it directly,
            // rather than on a second frosted card inside the band.
            ZStack {
                if AppAppearance.liquidGlass {
                    VisualEffectView(material: .underWindowBackground)
                        .opacity(0.7)
                        .clipShape(shape)
                } else {
                    VisualEffectView(material: .sidebar)
                        .overlay(Color(nsColor: .windowBackgroundColor).opacity(0.68))
                        .clipShape(shape)
                }
                shape
                    .fill(Color(nsColor: .windowBackgroundColor).opacity(scrim))
                    .glassEffect(AppAppearance.glass(), in: shape)
                    .overlay { shape.stroke(Color.primary.opacity(0.12), lineWidth: 0.5) }
            }
        }
        .ignoresSafeArea()
        .transaction { $0.disablesAnimations = true }
        .onExitCommand { if model.mode != .collapsed { model.dismiss() } }
        .onChange(of: capture.statusMessage) { _, message in
            let failed = message.hasPrefix("Error")
                || message.contains("denied")
                || message.contains("Screen Recording")
            if failed {
                model.failureNote = message
                model.mode = .consent
            } else if message == "Listening" {
                model.failureNote = nil
            }
        }
        .onChange(of: capture.isActive) { _, active in
            // Chat belongs to the live meeting; if recording stops while it's open,
            // collapse it (which re-sizes the band). Otherwise starting/stopping
            // recording while collapsed swaps between the idle and recording widths.
            if !active {
                model.preferRecordingShelf = false
            }
            if !active, model.mode == .chatInput || model.mode == .chatAnswer {
                model.dismiss()
            } else {
                if active, model.mode == .dictation {
                    DictationNotchSession.shared.yieldToMeeting()
                }
                NotchController.shared.syncCollapsedSize()
            }
        }
    }

    private var isMeetingPrompt: Bool {
        if case .meeting = model.mode { return true }
        return false
    }

    private var controlRow: some View {
        // Consent is self-contained (its own Cancel / Start), so the ears stay
        // empty then — no record toggle or close button to compete with it.
        HStack(spacing: 0) {
            if model.mode != .consent, model.mode != .dictation, !isMeetingPrompt {
                NotchRecordButton(capture: capture) {
                    model.recordTapped(isRecording: capture.isActive)
                }
            }
            Spacer(minLength: geometry.width * 0.5)
            rightControl
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// The right ear swaps by state: nothing during consent; a close button while
    /// the chat panel is open; while recording the notepad plus the meeting chat
    /// (notepad left of chat); otherwise just the notepad that surfaces the app.
    @ViewBuilder private var rightControl: some View {
        switch model.mode {
        case .consent, .meeting, .dictation:
            EmptyView()
        case .chatInput, .chatAnswer:
            NotchChatButton(isOpen: true) { model.dismiss() }
        case .collapsed:
            if capture.isActive {
                HStack(spacing: 10) {
                    NotchNotepadButton { NotchController.shared.openMainApp() }
                    NotchChatButton(isOpen: false) { model.openChat() }
                }
            } else {
                NotchNotepadButton { NotchController.shared.openMainApp() }
            }
        }
    }

    @ViewBuilder
    private func meetingPromptBody(_ prompt: MeetingNotchPrompt) -> some View {
        if prompt == .starting {
            startingBody()
        } else if prompt.showsConsent {
            detectedConsentBody(prompt)
        } else {
            VStack(alignment: .leading, spacing: 12) {
                meetingHeading(prompt.title)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Not Now") { model.dismiss() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    Button(prompt.primaryTitle) { meetingPrimary(prompt) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
    }

    /// Meeting Starting. Join opens the event. Consent is the next card.
    private func startingBody() -> some View {
        VStack(alignment: .leading, spacing: 8) {
            meetingHeading("Meeting Starting")
            if !model.startingTitle.isEmpty {
                Text(model.startingTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            if !model.startingDetail.isEmpty {
                Text(model.startingDetail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            HStack(spacing: 8) {
                Spacer()
                Button("Not Now") { model.dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("Join") { model.joinStartingMeeting() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
                    .disabled(model.startingJoinURL == nil)
            }
            .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    /// Meeting Detected and the consent notice are one panel. The actions sit
    /// on the bottom edge of the notch, in the space under the legal line.
    private func detectedConsentBody(_ prompt: MeetingNotchPrompt) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            meetingHeading(prompt.title)
            if prompt == .starting, !model.startingTitle.isEmpty {
                Text(model.startingTitle)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Text("Before starting, notify everyone that:")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.bottom, 2)
            consentLine("This meeting is being recorded for transcription.")
            consentLine("No audio is retained.")
            consentLine("The transcript is processed and stored locally on this device only.")
            consentLine("Anyone may object at any time — if they do, stop immediately.")
            Text("Users are solely responsible for ensuring compliance with applicable local laws, including obtaining necessary consents prior to recording or summarizing audio/meetings.")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 2)
            Spacer(minLength: 8)
            HStack(spacing: 8) {
                Spacer()
                Button("Not Now") { model.dismiss() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .keyboardShortcut(.cancelAction)
                Button("I’ve notified everyone — Start") { model.confirmConsent() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func meetingHeading(_ title: String) -> some View {
        HStack(spacing: 10) {
            Image(model.meetingIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(height: 28)
                .fixedSize(horizontal: true, vertical: false)
                .accessibilityHidden(true)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
        }
    }

    private func meetingPrimary(_ prompt: MeetingNotchPrompt) {
        switch prompt {
        case .detected, .starting: model.confirmConsent()
        case .ended: model.endDetectedMeeting()
        }
    }

    private var consentBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 6) {
                if let note = model.failureNote {
                    Text(note)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Text("Get consent from everyone")
                    .font(.system(size: 13, weight: .semibold))
                Text("Before starting, notify everyone that:")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 2)
                consentLine("This meeting is being recorded for transcription.")
                consentLine("No audio is retained.")
                consentLine("The transcript is processed and stored locally on this device only.")
                consentLine("Anyone may object at any time — if they do, stop immediately.")
                Text("Users are solely responsible for ensuring compliance with applicable local laws, including obtaining necessary consents prior to recording or summarizing audio/meetings.")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 2)
                HStack(spacing: 8) {
                    Spacer()
                    Button("Cancel") { model.dismiss() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .keyboardShortcut(.cancelAction)
                    Button("I’ve notified everyone — Start") { model.confirmConsent() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .scrollIndicators(.hidden)
    }

    /// One line under the camera. The record and note buttons stay off this mode.
    private var dictationBand: some View {
        let spoken = model.dictationLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let waiting = model.dictationCleaning || (spoken.isEmpty && model.dictationListening)
        return VStack(spacing: 0) {
            Color.clear
                .frame(height: geometry.height)
                .accessibilityHidden(true)
            Group {
                if waiting {
                    DictationWaitingDots()
                } else {
                    Text(spoken)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .frame(height: NotchMetrics.dictationShelf)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.dictationCleaning ? "Cleaning" : (waiting ? "Listening" : spoken))
    }

    /// One circle, then two, then three, with a gap between each. Drawn shapes,
    /// so they never collapse into a punctuation ellipsis.
    private struct DictationWaitingDots: View {
        @State private var count = 1
        private let tick = Timer.publish(every: 0.4, on: .main, in: .common).autoconnect()

        var body: some View {
            HStack(spacing: 4) {
                ForEach(0..<count, id: \.self) { _ in
                    Circle()
                        .fill(Color.secondary)
                        .frame(width: 2, height: 2)
                }
            }
            .frame(height: 16, alignment: .leading)
            .accessibilityLabel("Listening")
            .onReceive(tick) { _ in
                count = count % 3 + 1
            }
        }
    }

    private func consentLine(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color.accentColor)
                .padding(.top, 1)
            Text(text)
                .font(.system(size: 11))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var chatBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.mode == .chatAnswer {
                // The sent question, right-aligned as plain text (no bubble).
                Text(model.submittedQuery)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .trailing)
                    .multilineTextAlignment(.trailing)

                ScrollView {
                    Text(model.errorText ?? model.answer)
                        .font(.system(size: 12))
                        .foregroundStyle(model.errorText != nil
                                         ? Color(nsColor: .systemRed) : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }

            // Always at the bottom: the first question and every follow-up land here.
            chatInputField
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
        .padding(.top, 10)
        .animation(.easeInOut(duration: 0.22), value: model.mode)
        .onAppear { chatFocused = true }
    }

    /// The same send field as the note: a taller pill and an up arrow.
    private var chatInputField: some View {
        let trimmed = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        return HStack(spacing: 8) {
            TextField("Ask anything about this meeting", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(.primary)
                .focused($chatFocused)
                .onSubmit { model.submit() }
            Button { model.submit() } label: {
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
        .padding(.vertical, 10)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.55), in: .capsule)
        .glassEffect(AppAppearance.glass(interactive: true), in: .capsule)
        .overlay { Capsule().strokeBorder(.primary.opacity(0.18), lineWidth: 0.5) }
    }
}

/// Owns a borderless panel pinned over the menu-bar notch, drives its show/expand
/// state, and keeps it aligned as displays and settings change.
@MainActor
final class NotchController {
    static let shared = NotchController()

    let model = NotchModel()
    private var panel: NotchPanel?
    private var screenObserver: NSObjectProtocol?
    private var focusObservers: [NSObjectProtocol] = []
    private var modeCancellable: AnyCancellable?
    private var appliedMode: NotchMode = .collapsed
    private var previousApp: NSRunningApplication?
    private var wasOpen = false

    private init() {
        modeCancellable = model.$mode
            .removeDuplicates()
            .sink { [weak self] mode in self?.applyMode(mode) }
        startFocusObservers()
    }

    var isVisible: Bool { panel != nil }

    /// Whether a main app window exists to observe the notch's record ticks. When
    /// false (window closed), the notch drives capture directly so recording can
    /// still be started/stopped from the notch while running headless.
    var hasMainWindow: Bool {
        NSApp.windows.contains { !($0 is NotchPanel) && $0.canBecomeMain }
    }

    /// Wires the overlay to the app's live stores. Call before showing.
    func attach(capture: AudioCaptureController, engine: AskEngine, store: SessionStore) {
        model.capture = capture
        model.engine = engine
        model.store = store
        if isVisible { rehost() }
    }

    /// Off means the notch never appears, including for a detected meeting.
    var notchAllowed: Bool {
        if UserDefaults.standard.object(forKey: AppSettings.notchEnabledKey) == nil { return false }
        return UserDefaults.standard.bool(forKey: AppSettings.notchEnabledKey)
    }

    /// The notch shows a detected meeting only while Thread is closed or minimized.
    func setEnabled(_ enabled: Bool) {
        if enabled { syncVisibility() } else { hide() }
    }

    /// Whether the note window is the key window. A window left open behind
    /// another app does not count.
    var noteWindowIsKey: Bool { mainWindowIsFront }

    /// True only when the note window itself is the key window. A visible window
    /// sitting behind another app does not count, and neither does the notch panel.
    private var mainWindowIsFront: Bool {
        guard NSApp.isActive, let key = NSApp.keyWindow else { return false }
        return !(key is NotchPanel)
            && key.canBecomeMain
            && key.isVisible
            && !key.isMiniaturized
    }

    /// No visible note window, or every note window is minimized.
    private var noteWindowIsClosedOrMinimized: Bool {
        let windows = NSApp.windows.filter { !($0 is NotchPanel) && $0.canBecomeMain }
        if windows.isEmpty { return true }
        return windows.allSatisfy { !$0.isVisible || $0.isMiniaturized }
    }

    func syncVisibility() {
        guard notchAllowed else {
            hide()
            return
        }
        // A meeting card stays up even while the note window is in front.
        // Hiding it there marked the room as shown, so a new room never appeared.
        // Dictation and a recording that is still running keep the notch.
        if mainWindowIsFront, model.mode != .collapsed, model.mode != .dictation {
            if case .meeting = model.mode {
                // Fall through and show the card.
            } else {
                model.dismiss()
            }
        }
        // Nothing to show: no recording, no dictation, no meeting card.
        // Take the panel away entirely. A 1pt window still drew the idle buttons.
        if wantsSliver(for: model.mode) {
            conceal()
            return
        }
        if panel == nil {
            show()
        } else {
            applyMode(model.mode)
        }
    }

    /// Hides the overlay without clearing a recording, dictation, or meeting card.
    private func conceal() {
        guard panel != nil else { return }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        panel?.orderOut(nil)
        panel = nil
    }

    /// Idle is a 1pt sliver. A live transcription uses the real shelf, even while
    /// the note is in front, so it sits on the camera instead of drawing out of
    /// the sliver. Dictation and meeting cards are never the sliver.
    private func wantsSliver(for mode: NotchMode) -> Bool {
        if mode != .collapsed { return false }
        if model.preferRecordingShelf || model.capture?.isActive == true { return false }
        return true
    }

    private var recordingShelf: Bool {
        model.preferRecordingShelf || model.capture?.isActive == true
    }

    private func startFocusObservers() {
        let names: [Notification.Name] = [
            NSApplication.didBecomeActiveNotification,
            NSApplication.didResignActiveNotification,
            NSWindow.willCloseNotification,
            NSWindow.didResignKeyNotification,
            NSWindow.didBecomeKeyNotification,
            NSWindow.didMiniaturizeNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        for name in names {
            focusObservers.append(
                NotificationCenter.default.addObserver(
                    forName: name, object: nil, queue: .main
                ) { [weak self] note in
                    if let window = note.object as? NSWindow, window is NotchPanel { return }
                    let closed = note.name == NSWindow.willCloseNotification
                    Task { @MainActor in
                        self?.syncVisibility()
                        if closed {
                            // The window is still visible during willClose.
                            try? await Task.sleep(nanoseconds: 200_000_000)
                            self?.syncVisibility()
                        }
                    }
                }
            )
        }
    }

    /// Brings the main Thread window to the front from the notch's notepad button.
    /// The panel is non-activating, so we activate explicitly; if the user closed
    /// the window, re-opening the app bundle triggers the standard reopen that
    /// recreates a WindowGroup window.
    func openMainApp() {
        if model.capture?.isActive == true {
            model.revealRecordingNote = true
        }
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: {
            !($0 is NotchPanel) && $0.canBecomeMain
        }) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL,
                                               configuration: config)
        }
    }

    /// Re-renders the hosted view so a live change to Liquid Glass / theme is
    /// reflected without tearing the panel down.
    func refresh() {
        rehost()
        reposition()
    }

    /// Shows the shelf even while the note window is open. Meeting prompts stay
    /// behind `syncVisibility`; dictation is the exception.
    func ensureVisible() {
        guard notchAllowed else { return }
        show()
    }

    /// Opens the notch if it is hidden so a meeting prompt has somewhere to land.
    /// Call this after `mode` is already `.meeting`. Building the panel earlier,
    /// while the change is still in flight, leaves a full-size shelf with the
    /// idle controls and no prompt.
    func presentPrompt() {
        if AppSettings.usesBadge {
            BadgeController.shared.present(model)
            return
        }
        syncVisibility()
    }

    func show(for mode: NotchMode? = nil) {
        guard panel == nil else { applyMode(mode ?? model.mode); return }
        guard let geometry = NotchGeometry.current(), let capture = model.capture else { return }

        let sizing = mode ?? model.mode
        let recording = capture.isActive
        let size = NotchView.size(for: sizing, geometry: geometry, recording: recording,
                                  sliver: wantsSliver(for: sizing))
        let panel = NotchPanel(contentRect: NSRect(origin: .zero, size: size),
                               styleMask: [.borderless, .nonactivatingPanel],
                               backing: .buffered,
                               defer: false)
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces,
                                    .fullScreenAuxiliary,
                                    .stationary,
                                    .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        // Clickable controls, but it only takes keyboard focus when chat opens.
        panel.ignoresMouseEvents = false
        panel.isMovableByWindowBackground = false

        let host = NSHostingView(rootView: NotchView(geometry: geometry,
                                                     capture: capture,
                                                     model: model))
        // The view fills the frame we set. It must not grow the panel to its
        // own ideal size — that turns the thin recording shelf into a tall
        // empty sheet and keeps the main thread too busy to show words.
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = true
        host.autoresizingMask = [.width, .height]
        host.frame = NSRect(origin: .zero, size: size)
        panel.contentView = host
        self.panel = panel

        place(panel, frameFor(size, on: geometry.screen))
        panel.orderFrontRegardless()
        applyMode(sizing)

        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.rebuild() }
        }
    }

    func hide() {
        model.dismiss()
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
        panel?.orderOut(nil)
        panel = nil
    }

    /// Re-hosts the SwiftUI content (after attach or an appearance change).
    private func rehost() {
        guard let panel, let geometry = NotchGeometry.current(),
              let capture = model.capture else { return }
        if let host = panel.contentView as? NSHostingView<NotchView> {
            host.rootView = NotchView(geometry: geometry, capture: capture, model: model)
        }
    }

    /// Sizes the panel for the given mode and takes/returns keyboard focus on the
    /// open/close edge so typing never steals it mid-meeting.
    ///
    /// Uses the delivered `mode`, not the model getter: `@Published` fires in
    /// `willSet`, so `model.mode` still reads its old value here.
    private func applyMode(_ mode: NotchMode) {
        let previous = appliedMode
        appliedMode = mode
        // A meeting prompt can replace the shelf without going through the hotkey.
        // Stop the mic whenever dictation is no longer the mode on screen.
        if previous == .dictation, mode != .dictation {
            DictationNotchSession.shared.halt()
        }
        guard let panel, let geometry = NotchGeometry.current() else { return }
        // Nothing to show. Remove the window. Leaving it up is the empty card
        // that stays after Not Now, with the idle mic drawn in the old frame.
        if wantsSliver(for: mode) {
            if wasOpen { _ = previousApp?.activate() }
            previousApp = nil
            wasOpen = false
            conceal()
            return
        }
        let frame = frameFor(
            NotchView.size(for: mode, geometry: geometry, recording: recordingShelf,
                           sliver: false),
            on: geometry.screen)
        // Dictation is a taller resting shelf. It must not take keyboard focus.
        let open = mode != .collapsed && mode != .dictation

        if open && !wasOpen { previousApp = NSWorkspace.shared.frontmostApplication }

        place(panel, frame)

        if open && !wasOpen {
            panel.makeKeyAndOrderFront(nil)
        } else if !open && wasOpen {
            _ = previousApp?.activate()
            previousApp = nil
        }
        wasOpen = open
    }

    /// Pins the window to the recording shelf before speech startup begins.
    func snapToRecordingShelf() {
        guard let panel, let geometry = NotchGeometry.current() else { return }
        let size = NotchView.size(for: .collapsed, geometry: geometry, recording: true, sliver: false)
        place(panel, frameFor(size, on: geometry.screen))
    }

    /// Re-measures the notch and positions the panel over it at its current size.
    private func reposition() {
        guard let panel, let geometry = NotchGeometry.current() else { return }
        let size = NotchView.size(for: model.mode, geometry: geometry, recording: recordingShelf,
                                  sliver: wantsSliver(for: model.mode))
        place(panel, frameFor(size, on: geometry.screen))
    }

    /// Keeps the overlay exactly the size we chose. A hosting view will otherwise
    /// stretch a borderless panel up to its ideal height.
    private func place(_ panel: NotchPanel, _ frame: NSRect) {
        // Unlock first. The shelf lock was rejecting the wider meeting card,
        // so Meeting Starting drew into the notch width and the title clipped.
        panel.lockedSize = nil
        panel.contentMinSize = NSSize(width: 1, height: 1)
        panel.contentMaxSize = NSSize(width: 4000, height: 4000)
        panel.setFrame(frame, display: true)
        panel.lockedSize = frame.size
        panel.contentMinSize = frame.size
        panel.contentMaxSize = frame.size
        panel.contentView?.frame = NSRect(origin: .zero, size: frame.size)
    }

    /// Grows the shelf as raw text and rewrites are added.
    func syncDictationSize() {
        guard model.mode == .dictation else { return }
        reposition()
    }

    /// Re-sizes the collapsed band when recording starts or stops, since the idle
    /// and recording widths differ but both live in the `.collapsed` mode.
    func syncCollapsedSize() {
        guard model.mode == .collapsed else { return }
        syncVisibility()
    }

    private func frameFor(_ size: CGSize, on screen: NSScreen) -> NSRect {
        let frame = screen.frame
        return NSRect(x: frame.midX - size.width / 2,
                      y: frame.maxY - size.height,
                      width: size.width,
                      height: size.height)
    }

    /// Rebuilds after a display change, since the notched screen and its size may
    /// both differ.
    private func rebuild() {
        guard isVisible else { return }
        hide()
        show()
    }
}
