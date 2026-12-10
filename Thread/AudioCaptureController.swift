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

import Foundation
import AVFoundation
import ScreenCaptureKit
import Speech
import Combine
import CoreAudio
import AppKit
import QuartzCore

enum Speaker: String {
    case you = "You"
    case meeting = "Meeting"
}

/// A lock-guarded handle to a transcriber so realtime audio callbacks (mic tap,
/// SCStream) can feed it directly off the main actor. `feed` is already safe to
/// call from any thread; this just makes swapping/clearing the reference safe.
final class TranscriberBox: @unchecked Sendable {
    private let lock = NSLock()
    private var transcriber: (any LiveTranscriber)?

    func set(_ value: (any LiveTranscriber)?) {
        lock.lock(); transcriber = value; lock.unlock()
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        lock.lock(); let t = transcriber; lock.unlock()
        t?.feed(buffer)
    }
}

/// Thread-safe count of mic buffers received, so the watchdog can tell whether
/// the tap is actually delivering audio.
final class MicBufferCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _count = 0
    var count: Int { lock.lock(); defer { lock.unlock() }; return _count }
    func tick() { lock.lock(); _count += 1; lock.unlock() }
}

struct TranscriptEntry: Identifiable {
    let id = UUID()
    let speaker: Speaker
    var text: String
    var date: Date
    /// Resolved display name for a `.meeting` turn, from on-screen speaker
    /// detection. Nil until (or unless) detection attributes it. Never set for
    /// `.you` (that's always the local user).
    var speakerName: String? = nil
    /// When this turn's audio began, used to query the speaker timeline over the
    /// turn's real span rather than just its finalization instant.
    var startedAt: Date = Date()
    /// Same-language pieces in spoken order. The visible `text` is these joined.
    var pieces: [SpokenPiece] = []
}

struct SpokenPiece {
    var text: String
    var spokenAt: TimeInterval
}

/// A stretch that is still being heard or decided. The bubble shows the title, not the words.
struct LivePhase: Identifiable, Equatable {
    var id: String
    var title: String
    var at: Date
    var speakerName: String?
}

/// The lines of a recording. Published on its own so the transcript can update
/// without the rest of the window rebuilding on every word.
@MainActor
final class LiveLines: ObservableObject {
    @Published var entries: [TranscriptEntry] = []
    @Published var youVolatile = ""
    @Published var meetingVolatile = ""
    @Published var meetingVolatileSpeaker: String?
    /// The extra language's still-changing line, kept apart from the meeting language.
    @Published var youPeerVolatile = ""
    @Published var youPeerName: String?
    @Published var meetingPeerVolatile = ""
    @Published var meetingPeerName: String?
    /// Stretches still being decided when the note has extra languages.
    @Published var youPhases: [LivePhase] = []
    @Published var meetingPhases: [LivePhase] = []
    @Published var localUserName: String?
    @Published private(set) var transcriptRevision = 0

    func bumpRevision() { transcriptRevision &+= 1 }
}

/// The note being typed. Published on its own so a keystroke does not rebuild
/// the window that is also drawing the transcript.
@MainActor
final class NoteBuffer: ObservableObject {
    /// Markdown SwiftUI is allowed to see. Keystrokes update this after a pause.
    @Published var markdown: String = ""
    /// Reads the text view immediately. Set while that editor is on screen.
    var pull: (() -> String)?
    var pullOwner: ObjectIdentifier?

    /// Publishes letters that are still only in the text view.
    func flush() {
        _ = pull?()
    }
}

/// While a letter is being typed, meeting work waits and runs once the typing pauses.
/// Finished lines are kept in order. Live words collapse to the latest one.
/// Speaker samples are not touched; only the label update waits.
final class TypingPace: @unchecked Sendable {
    static let shared = TypingPace()
    private let lock = NSLock()
    private var quietUntil = Date.distantPast
    private var pending: [(key: String?, work: @MainActor () -> Void)] = []
    private var flushArmed = false
    /// Long enough that a normal gap between letters still counts as typing.
    private let gap: TimeInterval = 0.45

    var isTyping: Bool {
        lock.lock()
        defer { lock.unlock() }
        return Date() < quietUntil
    }

    func noteKeystroke() {
        lock.lock()
        quietUntil = Date().addingTimeInterval(gap)
        lock.unlock()
        armFlush()
    }

    /// Runs `work` now, or holds it until typing pauses.
    /// The same `key` keeps only the latest call. `nil` keeps every call, in order.
    func deliver(coalesce key: String?, _ work: @escaping @MainActor () -> Void) {
        lock.lock()
        let typing = Date() < quietUntil
        if typing {
            if let key, let last = pending.indices.last, pending[last].key == key {
                pending[last] = (key, work)
            } else {
                pending.append((key, work))
            }
            lock.unlock()
            armFlush()
            return
        }
        lock.unlock()
        Task { @MainActor in work() }
    }

    private func armFlush() {
        lock.lock()
        let delay = max(0.05, quietUntil.timeIntervalSinceNow)
        if flushArmed {
            lock.unlock()
            return
        }
        flushArmed = true
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            self?.flush()
        }
    }

    private func flush() {
        dispatchPrecondition(condition: .onQueue(.main))
        lock.lock()
        if Date() < quietUntil {
            let delay = max(0.05, quietUntil.timeIntervalSinceNow)
            lock.unlock()
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.flush()
            }
            return
        }
        let batch = pending
        pending.removeAll()
        flushArmed = false
        lock.unlock()
        MainActor.assumeIsolated {
            for item in batch {
                item.work()
            }
        }
    }
}

@MainActor
final class AudioCaptureController: NSObject, ObservableObject {

    /// One extra meeting language to run beside the default, when the note has one.
    var peerLocaleIDs: [String] = []
    /// Recognizers built while a consent card is up, so Start does not load them.
    private var prepared: PreparedCapture?
    private var prepareTask: Task<Void, Never>?
    private var preparingKey: String?
    private var prepareGeneration = 0
    private var cachedDisplay: SCDisplay?
    private var cachedDisplayAt = Date.distantPast
    @Published var isRunning = false
    @Published var isStarting = false
    /// True while the stopped recording is finishing its last line and saving.
    @Published var isFinishing = false
    @Published var statusMessage = "Idle"

    var isActive: Bool { isRunning || isStarting || isFinishing }
    private var abortStart = false

    /// High-frequency transcript state. Views that draw the lines observe this.
    /// The window does not, so a new word does not rebuild the sidebar.
    let lines = LiveLines()

    var entries: [TranscriptEntry] { lines.entries }
    var youVolatile: String { lines.youVolatile }
    var meetingVolatile: String { lines.meetingVolatile }
    var meetingVolatileSpeaker: String? { lines.meetingVolatileSpeaker }
    var youPeerVolatile: String { lines.youPeerVolatile }
    var youPeerName: String? { lines.youPeerName }
    var meetingPeerVolatile: String { lines.meetingPeerVolatile }
    var meetingPeerName: String? { lines.meetingPeerName }
    var youPhases: [LivePhase] { lines.youPhases }
    var meetingPhases: [LivePhase] { lines.meetingPhases }
    var localUserName: String? { lines.localUserName }
    var transcriptRevision: Int { lines.transcriptRevision }
    /// Free-form user notes (Markdown) for the in-progress session.
    /// Held off this object so typing does not republish the recording.
    let noteBuffer = NoteBuffer()
    var notes: String {
        get {
            noteBuffer.flush()
            return noteBuffer.markdown
        }
        set {
            guard noteBuffer.markdown != newValue else { return }
            noteBuffer.markdown = newValue
        }
    }

    /// Title for the in-progress session.
    var currentTitle = ""
    /// When the current recording started (for the transcript segment's range).
    private(set) var startedAt: Date?
    /// Set when this recording should be appended into an existing saved session
    /// (rather than creating a new file). Holds the target file and the file's
    /// transcript markdown captured at append-start, so autosave/finish can
    /// rebuild it as `base + new segment`. Cleared when capture finishes.
    var appendTarget: URL?
    var appendBaseTranscript: String?
    /// Called when a session ends with content, so it can be persisted. Fires
    /// before the transcript is cleared. Args: title, entries, notes.
    var onFinish: ((String, [TranscriptEntry], String) -> Void)?
    /// Called periodically while recording so the in-progress transcript can be
    /// autosaved (a crash/quit then loses only the last few seconds).
    var onAutosave: ((String, [TranscriptEntry], String) -> Void)?
    /// Applies learned glossary terms to transcript text as it arrives, so
    /// already-known proper nouns (e.g. "Taksina") self-correct live. Set by the
    /// view; a no-op when nil.
    var correct: (@MainActor (String) -> String)?
    private var autosaveTask: Task<Void, Never>?

    private let micEngine = AVAudioEngine()
    private var micTranscriber: (any LiveTranscriber)?
    private var systemTranscriber: (any LiveTranscriber)?
    private var scStream: SCStream?

    // Thread-safe handles the realtime audio callbacks feed WITHOUT hopping to
    // the main actor. Hopping every audio buffer to @MainActor floods the main
    // queue and starves the UI (the Stop button becomes unclickable).
    private let micBox = TranscriberBox()
    private let systemBox = TranscriberBox()
    private lazy var micTranscriptionGate = MicrophoneTranscriptionGate {
        [micBox] buffer in
        micBox.feed(buffer)
    }
    private lazy var meetMuteMonitor = BrowserMeetingMuteMonitor(
        gate: micTranscriptionGate
    )

    private let audioSampleQueue = DispatchQueue(label: "com.thread.sck.audio")
    private let screenSampleQueue = DispatchQueue(label: "com.thread.sck.screen")
    /// Loudness shape of the mic and the system stream, for multi-language echo.
    nonisolated(unsafe) private let playbackWave = PlaybackWave()

    // Mic capture health. `usingVoiceProcessing` is true only while Apple's AEC is
    // actually running; the watchdog falls back to a plain mic if AEC delivers no
    // audio (it breaks the mic on some hardware).
    private var micCounter = MicBufferCounter()
    private var usingVoiceProcessing = false
    private var micWatchdog: Task<Void, Never>?
    // Apple's voice-processing (AEC) is too flaky on some Macs (varying channel
    // counts, intermittent -10875 errors, sometimes no audio), so we default to a
    // plain mic + software de-dupe. Flip to true to re-experiment with AEC.
    private let attemptVoiceProcessing = false

    // Software echo suppression, used only when real AEC is NOT active. Recent
    // "Meeting" lines are remembered so a matching "You" line (speaker echo) can
    // be dropped before it's ever shown.
    private struct RecentLine { let tokens: [String]; let date: Date }
    private var recentMeeting: [RecentLine] = []
    private let echoWindow: TimeInterval = 8
    private let minEchoWords = 2

    // On-screen speaker detection (Google Meet). Fully async: only ever consulted
    // to *label* meeting turns; never blocks transcription.
    private let speakerMonitor = SpeakerVisionMonitor.shared
    /// When the current meeting turn's audio began (for timeline queries).
    private var meetingTurnStart: Date?
    /// When the current "You" turn's audio began (to query who was glowing).
    private var youTurnStart: Date?
    /// Audio clock of the microphone line currently being recognized.
    private var micAudioSpan: (start: TimeInterval, end: TimeInterval)?
    /// Mic words already written because someone else spoke in the middle.
    /// The recognizer later sends the whole turn again; this prefix is skipped.
    private var youClosed = ""
    private var youClosedAt: Date?
    /// Running vote for the local user's name across your turns; the mode wins.
    private var localNameTally: [String: Int] = [:]
    private var lastReconcileAt = Date.distantPast

    // Output-volume compensation for AEC comm-mode ducking. Only applied when AEC
    // is confirmed working; restored on stop / quit.
    private let volumeBoost: Float = 0.12
    private var boostedDevice: AudioDeviceID?
    private var preBoostVolume: Float?

    override init() {
        super.init()
        meetMuteMonitor.start()
        // Safety net: if the app quits mid-session, put the volume back.
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restoreOutputVolume() }
        }
    }

    /// Stop any running capture and clear the transcript for a fresh session.
    func newSession() {
        if isRunning || isStarting {
            isRunning = false
            isStarting = false
            abortStart = true
            finishCapture(persist: true)
        } else if !isFinishing {
            resetTranscripts()
        }
    }

    // MARK: - Start

    func start(title: String = "") {
        guard !isRunning, !isStarting, !isFinishing else { return }
        meetMuteMonitor.requestAccessIfNeeded()
        meetMuteMonitor.beginRecording()
        currentTitle = title
        startedAt = Date()
        // Flip UI state instantly so the button responds on click.
        isStarting = true
        abortStart = false
        statusMessage = "Starting"
        captureLog("start screen=\(CGPreflightScreenCaptureAccess())")
        TranscriptionDiagnostics.shared.beginSession()
        Task { @MainActor in
            do {
                guard await requestPermissions() else {
                    statusMessage = "Microphone or speech permission denied."
                    captureLog("permissions denied")
                    isStarting = false
                    meetMuteMonitor.endRecording()
                    return
                }
                try ensureScreenCapture()

                resetTranscripts()
                playbackWave.setActive(true)
                let session = try await takePrepared(extraIDs: peerLocaleIDs)
                micTranscriber = session.mic
                systemTranscriber = session.system
                cachedDisplay = session.display ?? cachedDisplay
                micBox.set(micTranscriber)
                systemBox.set(systemTranscriber)
                try startMic()
                try await startSystemAudio()

                // User hit Stop while we were still spinning up.
                if abortStart {
                    captureLog("aborted during start")
                    finishCapture(persist: false)
                    isStarting = false
                    return
                }

                isRunning = true
                isStarting = false
                if let peer = (micTranscriber as? MeetingTranscriber)?.peerStatus {
                    statusMessage = "Listening · \(peer)"
                    captureLog("listening peer=\(peer)")
                } else {
                    statusMessage = "Listening"
                    captureLog("listening")
                }
                MeetRecordingTreeLog.shared.start()
                startMicWatchdog()
                startAutosave()
                startSpeakerDetection()
            } catch {
                let message = error.localizedDescription
                statusMessage = "Error: \(message)"
                captureLog("failed: \(message)")
                isStarting = false
                finishCapture(persist: false)
            }
        }
    }

    /// Autosaves the in-progress transcript every few seconds while recording.
    private func startAutosave() {
        autosaveTask?.cancel()
        autosaveTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard let self, !Task.isCancelled, self.isRunning else { break }
                if !self.entries.isEmpty {
                    self.onAutosave?(self.currentTitle, self.entries, self.notes)
                }
            }
        }
    }

    /// Starts on-screen speaker detection and wires its samples to an async
    /// backfill of recently committed meeting turns. Nothing here can slow the
    /// transcript: samples arrive off-thread and only trigger a throttled,
    /// main-actor label update.
    private func startSpeakerDetection() {
        speakerMonitor.timeline.onSample = { [weak self] in
            TypingPace.shared.deliver(coalesce: "speaker") { [weak self] in
                self?.reconcileSpeakerNames()
            }
        }
        speakerMonitor.start()
    }

    /// Fills in (or corrects) speaker names on recent meeting turns from the
    /// timeline. Throttled and cheap; safe to call often.
    private func reconcileSpeakerNames() {
        let now = Date()
        guard now.timeIntervalSince(lastReconcileAt) >= 0.4 else { return }
        lastReconcileAt = now

        lines.meetingVolatileSpeaker = speakerMonitor.timeline.currentName()
        if let mine = speakerMonitor.localName, mine != lines.localUserName {
            lines.localUserName = mine
            backfillLocalName()
        }

        var changed = false
        // Only the last few meeting turns are still "settling".
        let recent = entries.indices.suffix(6)
        for index in recent where entries[index].speaker == .meeting {
            let resolved = speakerMonitor.timeline.dominantName(
                from: entries[index].startedAt, to: entries[index].date,
                pad: 0.4, minShare: 0.6, minSamples: 1)
            if let resolved, resolved != entries[index].speakerName,
               resolved != lines.localUserName {
                lines.entries[index].speakerName = resolved
                changed = true
            }
        }
        if carryForwardMeetingNames() { changed = true }
        if changed { lines.bumpRevision() }
    }

    /// Fills unlabeled meeting turns by inheriting the previous meeting speaker,
    /// but only when no *different* participant was detected during the turn
    /// (Meet's speaking marker flickers off in pauses, so a continuing speaker's
    /// short turn can land with zero samples). Safe in multi-party calls: anyone
    /// else who actually spoke would have glowed and resolved on their own.
    /// Returns whether anything changed. Walks in spoken (startedAt) order.
    @discardableResult
    private func carryForwardMeetingNames() -> Bool {
        let maxGap: TimeInterval = 12
        let ordered = entries.indices.sorted { entries[$0].startedAt < entries[$1].startedAt }
        var lastName: String?
        var lastEnd: Date?
        var changed = false
        for index in ordered where entries[index].speaker == .meeting {
            if let name = entries[index].speakerName {
                lastName = name
                lastEnd = entries[index].date
                continue
            }
            guard let carry = lastName, let end = lastEnd,
                  entries[index].startedAt.timeIntervalSince(end) < maxGap else { continue }
            let seen = speakerMonitor.timeline.namesInWindow(
                from: entries[index].startedAt, to: entries[index].date)
            guard seen.isSubset(of: [carry]) else { continue } // empty or only `carry`
            lines.entries[index].speakerName = carry
            lastEnd = entries[index].date
            changed = true
        }
        return changed
    }

    /// Vote a name detected during a "You" turn in as the local user's name.
    /// Once a clear winner emerges it's applied to every "You" turn, so all your
    /// bubbles read consistently even for short turns that don't resolve alone.
    private func learnLocalName(_ candidate: String) {
        localNameTally[candidate, default: 0] += 1
        guard let winner = localNameTally.max(by: { $0.value < $1.value })?.key,
              winner != lines.localUserName else { return }
        lines.localUserName = winner
        backfillLocalName()
    }

    /// The Mac account's full name ("James Barker"), used for your own bubbles on
    /// surfaces that never show your name to us. Nil when it's unset or a login
    /// shortname, which reads worse than no label at all.
    private func accountFullName() -> String? {
        let full = NSFullUserName().trimmingCharacters(in: .whitespacesAndNewlines)
        guard full.contains(" "), full != NSUserName() else { return nil }
        return full
    }

    private func backfillLocalName() {
        guard let name = lines.localUserName else { return }
        var changed = false
        for index in entries.indices
        where entries[index].speaker == .you && entries[index].speakerName != name {
            lines.entries[index].speakerName = name
            changed = true
        }
        if changed { lines.bumpRevision() }
    }

    /// Recognizers loaded ahead of Start. Audio stays off until the mic and the capture stream start.
    private struct PreparedCapture {
        var key: String
        var mic: any LiveTranscriber
        var system: any LiveTranscriber
        var display: SCDisplay?

        func shutdown() async {
            await mic.stop()
            await system.stop()
        }
    }

    /// Languages a prepared recording belongs to. The default language plus extras.
    private static func prepareKey(extraIDs: [String]) -> String {
        let base = MeetingLanguageSetting.locale.identifier(.bcp47)
        let extras = extraIDs
            .filter { $0 != base }
            .prefix(NoteLanguages.maxCount)
            .sorted()
        return ([base] + extras).joined(separator: "|")
    }

    /// Loads the speech recognizers and the window list while consent is on screen.
    /// Nothing is recorded until `start`. The same languages are reused if already loaded.
    func warmForConsent(extraIDs: [String]) {
        guard !isRunning, !isStarting, !isFinishing else { return }
        let key = Self.prepareKey(extraIDs: extraIDs)
        if prepared?.key == key || preparingKey == key { return }
        prepareGeneration += 1
        let generation = prepareGeneration
        preparingKey = key
        captureLog("warm \(key)")
        prepareTask = Task { @MainActor in
            do {
                let session = try await self.buildPrepared(extraIDs: extraIDs)
                guard generation == self.prepareGeneration else {
                    await session.shutdown()
                    return
                }
                if let old = self.prepared, old.key != session.key {
                    self.prepared = nil
                    await old.shutdown()
                }
                guard generation == self.prepareGeneration else {
                    await session.shutdown()
                    return
                }
                self.prepared = session
                self.captureLog("warm ready \(session.key)")
            } catch {
                self.captureLog("warm failed \(error.localizedDescription)")
            }
            if self.preparingKey == key { self.preparingKey = nil }
        }
    }

    /// Uses the recognizers consent already loaded, or builds them now.
    private func takePrepared(extraIDs: [String]) async throws -> PreparedCapture {
        let key = Self.prepareKey(extraIDs: extraIDs)
        if preparingKey == key, let prepareTask {
            _ = await prepareTask.value
        }
        if let ready = prepared, ready.key == key {
            prepared = nil
            captureLog("warm used \(key)")
            return ready
        }
        if let stale = prepared {
            prepared = nil
            await stale.shutdown()
        }
        captureLog("warm missed \(key)")
        return try await buildPrepared(extraIDs: extraIDs)
    }

    private func buildPrepared(extraIDs: [String]) async throws -> PreparedCapture {
        async let displayRefresh: Void = refreshDisplayCache()
        do {
            let budget = await SpeechLocaleBudget.prepare(
                meeting: MeetingLanguageSetting.locale,
                extraIDs: extraIDs
            )
            captureLog(budget)
            let mic = try await makeTranscriber(source: .mic, applying: applyMic, peerLocaleIDs: extraIDs)
            do {
                let system = try await makeTranscriber(source: .system, applying: applySystem, peerLocaleIDs: extraIDs)
                _ = await displayRefresh
                return PreparedCapture(key: Self.prepareKey(extraIDs: extraIDs), mic: mic, system: system, display: cachedDisplay)
            } catch {
                await mic.stop()
                throw error
            }
        } catch {
            _ = await displayRefresh
            throw error
        }
    }

    private func refreshDisplayCache() async {
        guard CGPreflightScreenCaptureAccess() else { return }
        guard let display = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false).displays.first else { return }
        cachedDisplay = display
        cachedDisplayAt = Date()
    }

    private func displayForCapture() async throws -> SCDisplay {
        if let cachedDisplay, Date().timeIntervalSince(cachedDisplayAt) < 30 {
            return cachedDisplay
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw NSError(domain: "Thread", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for system audio capture."])
        }
        cachedDisplay = display
        cachedDisplayAt = Date()
        return display
    }

    private func makeTranscriber(
        source: TranscriptionSource,
        applying apply: @escaping (String, Bool) -> Void,
        peerLocaleIDs: [String]
    ) async throws -> any LiveTranscriber {
        let transcriber = LiveTranscriberFactory.make(source: source, peerLocaleIDs: peerLocaleIDs)
        if let meeting = transcriber as? MeetingTranscriber {
            meeting.onStatus = { [weak self] line in
                Task { @MainActor in self?.captureLog(line) }
            }
            meeting.onWinner = { [weak self] text, isFinal, label, spokenAt, spokenEnd in
                let speaker: Speaker = source == .mic ? .you : .meeting
                TypingPace.shared.deliver(coalesce: isFinal ? nil : "winner-\(speaker.rawValue)") {
                    guard let self else { return }
                    let multi = !self.peerLocaleIDs.isEmpty
                    if speaker == .you { self.lines.youVolatile = "" }
                    else { self.lines.meetingVolatile = "" }
                    if isFinal {
                        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                        self.commitLane(text, speaker: speaker, lane: label,
                                        spokenAt: spokenAt, spokenEnd: spokenEnd, clearDraft: true)
                        self.clearPeerDraft(speaker)
                    } else if multi || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        self.clearPeerDraft(speaker)
                    } else {
                        self.setPeerDraft(text, speaker: speaker, lane: label)
                    }
                    self.lines.bumpRevision()
                }
            }
            meeting.onPhases = { [weak self] phases in
                let speaker: Speaker = source == .mic ? .you : .meeting
                TypingPace.shared.deliver(coalesce: "phases-\(speaker.rawValue)") {
                    guard let self else { return }
                    let origin = self.startedAt ?? Date()
                    let mapped = phases.map { phase in
                        let at = origin.addingTimeInterval(phase.spokenAt)
                        return LivePhase(
                            id: phase.id, title: phase.title, at: at,
                            speakerName: self.personName(for: speaker, around: at)
                        )
                    }
                    if speaker == .you {
                        if self.lines.youPhases != mapped { self.lines.youPhases = mapped }
                    } else if self.lines.meetingPhases != mapped {
                        self.lines.meetingPhases = mapped
                    }
                    self.lines.bumpRevision()
                }
            }
            meeting.onPeer = { [weak self] text, isFinal in
                let name = meeting.peerStatus ?? "Extra"
                let speaker: Speaker = source == .mic ? .you : .meeting
                TypingPace.shared.deliver(coalesce: isFinal ? nil : "peer-\(speaker.rawValue)") {
                    guard let self else { return }
                    if isFinal {
                        self.commitLane(text, speaker: speaker, lane: name, clearDraft: false)
                        self.clearPeerDraft(speaker)
                    } else {
                        self.setPeerDraft(text, speaker: speaker, lane: name)
                    }
                    self.lines.bumpRevision()
                }
            }
        }
        transcriber.onUpdate = { [weak self] text, isFinal, resultReceivedUptime in
            let span = (transcriber as? MeetingTranscriber)?.audioSpan
            TypingPace.shared.deliver(coalesce: isFinal ? nil : "update-\(source.rawValue)") { [weak self] in
                guard let self else { return }
                let mainStartedUptime = TranscriptionDiagnostics.shared.recordMainStart(
                    source: source,
                    isFinal: isFinal,
                    resultReceivedUptime: resultReceivedUptime
                )
                if source == .mic {
                    self.micAudioSpan = span
                    if isFinal, let span, self.micMatchesCall(span) {
                        self.lines.youVolatile = ""
                        self.youTurnStart = nil
                        self.youClosed = ""
                        self.youClosedAt = nil
                        self.lines.bumpRevision()
                        TranscriptionDiagnostics.shared.recordMainCommit(
                            revision: self.transcriptRevision,
                            source: source,
                            isFinal: isFinal,
                            mainStartedUptime: mainStartedUptime
                        )
                        return
                    }
                }
                if isFinal, let lane = (transcriber as? MeetingTranscriber)?.primaryLaneLabel {
                    self.commitLane(text, speaker: source == .mic ? .you : .meeting,
                                    lane: lane, clearDraft: true)
                } else {
                    apply(text, isFinal)
                }
                self.lines.bumpRevision()
                TranscriptionDiagnostics.shared.recordMainCommit(
                    revision: self.transcriptRevision,
                    source: source,
                    isFinal: isFinal,
                    mainStartedUptime: mainStartedUptime
                )
            }
        }
        transcriber.onError = { [weak self] error in
            Task { @MainActor in self?.statusMessage = "Transcription error: \(error.localizedDescription)" }
        }
        try await transcriber.start()
        return transcriber
    }

    // MARK: - Microphone (AVAudioEngine)

    /// A silent copy, so a speaker slice is not transcribed and the clock stays put.
    private static func silenced(_ source: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let destination = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else { return nil }
        destination.frameLength = source.frameLength
        let frames = Int(source.frameLength)
        let channels = Int(source.format.channelCount)
        if let data = destination.floatChannelData {
            for channel in 0..<channels {
                memset(data[channel], 0, frames * MemoryLayout<Float>.size)
            }
        } else if let data = destination.int16ChannelData {
            for channel in 0..<channels {
                memset(data[channel], 0, frames * MemoryLayout<Int16>.size)
            }
        }
        return destination
    }

    private func startMic() throws {
        let input = micEngine.inputNode
        micCounter = MicBufferCounter()

        // Optionally attempt Apple's voice-processing (AEC) to cancel speaker
        // echo. On some Macs enabling it reconfigures the input to a multichannel
        // format and the tap stops firing unless the engine's render loop is
        // actively pulling — so we also route the mic into a MUTED mixer to keep
        // the graph running, and a watchdog falls back to a plain mic if audio
        // still doesn't flow. Disabled by default (too flaky); see the flag.
        usingVoiceProcessing = false
        if attemptVoiceProcessing {
            do {
                try input.setVoiceProcessingEnabled(true)
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(
                        enableAdvancedDucking: false, duckingLevel: .min)
                let mixer = micEngine.mainMixerNode
                micEngine.connect(input, to: mixer, format: input.outputFormat(forBus: 0))
                mixer.outputVolume = 0
                usingVoiceProcessing = true
            } catch {
                usingVoiceProcessing = false
            }
        }

        let format = input.outputFormat(forBus: 0)
        let wave = playbackWave
        input.installTap(onBus: 0, bufferSize: 2048, format: format) {
            [micCounter, micTranscriptionGate, wave] buffer, _ in
            let started = CACurrentMediaTime()
            micCounter.tick()
            wave.append(buffer, source: .mic)
            let heard = wave.latestIsEcho() ? Self.silenced(buffer) ?? buffer : buffer
            micTranscriptionGate.process(heard)
            TranscriptionDiagnostics.shared.recordCaptureCallback(
                source: .mic,
                frames: Int(buffer.frameLength),
                sampleRate: buffer.format.sampleRate,
                workMS: (CACurrentMediaTime() - started) * 1_000
            )
        }
        micEngine.prepare()
        try micEngine.start()
    }

    /// If AEC was enabled but delivers no audio shortly after start, tear it down
    /// and restart the mic without voice-processing so "You" always transcribes.
    private func startMicWatchdog() {
        micWatchdog?.cancel()
        guard usingVoiceProcessing else { return }
        micWatchdog = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self, !Task.isCancelled, self.isRunning else { return }
            if self.micCounter.count == 0 {
                self.restartMicWithoutAEC()
            } else {
                self.boostOutputVolume()
            }
        }
    }

    private func restartMicWithoutAEC() {
        let input = micEngine.inputNode
        input.removeTap(onBus: 0)
        if micEngine.isRunning { micEngine.stop() }
        micEngine.disconnectNodeOutput(input)
        try? input.setVoiceProcessingEnabled(false)
        usingVoiceProcessing = false
        micCounter = MicBufferCounter()
        let format = input.outputFormat(forBus: 0)
        let wave = playbackWave
        input.installTap(onBus: 0, bufferSize: 2048, format: format) {
            [micCounter, micTranscriptionGate, wave] buffer, _ in
            let started = CACurrentMediaTime()
            micCounter.tick()
            wave.append(buffer, source: .mic)
            let heard = wave.latestIsEcho() ? Self.silenced(buffer) ?? buffer : buffer
            micTranscriptionGate.process(heard)
            TranscriptionDiagnostics.shared.recordCaptureCallback(
                source: .mic,
                frames: Int(buffer.frameLength),
                sampleRate: buffer.format.sampleRate,
                workMS: (CACurrentMediaTime() - started) * 1_000
            )
        }
        micEngine.prepare()
        try? micEngine.start()
    }

    // MARK: - System audio (ScreenCaptureKit)

    private func startSystemAudio() async throws {
        let usedCache = cachedDisplay != nil && Date().timeIntervalSince(cachedDisplayAt) < 30
        let display = try await displayForCapture()
        do {
            try await startSystemStream(on: display)
        } catch {
            guard usedCache else { throw error }
            cachedDisplay = nil
            try await startSystemStream(on: try await displayForCapture())
        }
    }

    private func startSystemStream(on display: SCDisplay) async throws {
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        // Minimal video: SCStream needs a video consumer, but we only care about audio.
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 6)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioSampleQueue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: screenSampleQueue)
        try await stream.startCapture()
        scStream = stream
    }

    // MARK: - Stop

    func stop() {
        guard isRunning || isStarting else { return }
        let caller = Thread.callStackSymbols.prefix(6).joined(separator: " | ")
        captureLog("stop running=\(isRunning) starting=\(isStarting) \(caller)")
        abortStart = true
        isRunning = false
        isStarting = false
        statusMessage = "Saving"
        // The mic stops here, inline. Saving waits until the models finish their
        // last line, so a Dutch sentence that closes on Stop is still kept.
        finishCapture(persist: true)
    }

    /// Stops the microphone immediately. The note is saved after the transcribers
    /// finish, while their callbacks are still attached.
    private func finishCapture(persist: Bool) {
        playbackWave.setActive(false)
        meetMuteMonitor.endRecording()
        speakerMonitor.timeline.onSample = nil
        speakerMonitor.stop()
        lines.meetingVolatileSpeaker = nil
        meetingTurnStart = nil
        autosaveTask?.cancel()
        autosaveTask = nil
        micWatchdog?.cancel()
        micWatchdog = nil

        restoreOutputVolume()

        micBox.set(nil)
        systemBox.set(nil)

        let input = micEngine.inputNode
        input.removeTap(onBus: 0)
        if micEngine.isRunning { micEngine.stop() }
        if usingVoiceProcessing {
            micEngine.disconnectNodeOutput(input)
            try? input.setVoiceProcessingEnabled(false)
            usingVoiceProcessing = false
        }

        let mic = micTranscriber
        let system = systemTranscriber
        micTranscriber = nil
        systemTranscriber = nil
        let stream = scStream
        scStream = nil

        if isFinishing {
            // Stop arrived while a model was still loading, so the engines exist
            // only now. Shut them down without saving a second time.
            Task.detached {
                if let stream { try? await stream.stopCapture() }
                await mic?.stop()
                await system?.stop()
            }
            return
        }
        isFinishing = true

        Task.detached { [weak self] in
            if let stream { try? await stream.stopCapture() }
            await mic?.stop()
            await system?.stop()
            await self?.commitFinishedCapture(mic: mic, system: system, persist: persist)
        }
    }

    private func commitFinishedCapture(mic: (any LiveTranscriber)?,
                                       system: (any LiveTranscriber)?,
                                       persist: Bool) {
        // Result hops queued during finalize run before this yield returns.
        Task { @MainActor in
            await Task.yield()
            self.flushOpenDrafts()
            if persist && (!self.entries.isEmpty
                           || !self.notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) {
                self.onFinish?(self.currentTitle, self.entries, self.notes)
            }
            mic?.onUpdate = nil
            mic?.onError = nil
            system?.onUpdate = nil
            system?.onError = nil
            (mic as? MeetingTranscriber)?.onPeer = nil
            (system as? MeetingTranscriber)?.onPeer = nil
            (mic as? MeetingTranscriber)?.onPhases = nil
            (system as? MeetingTranscriber)?.onPhases = nil
            self.resetTranscripts()
            self.currentTitle = ""
            self.appendTarget = nil
            self.appendBaseTranscript = nil
            self.startedAt = nil
            TranscriptionDiagnostics.shared.endSession()
            MeetRecordingTreeLog.shared.stop()
            self.isFinishing = false
            self.statusMessage = "Idle"
        }
    }

    // MARK: - Transcript assembly

    /// Turns the live draft into a saved line so stopping mid-sentence keeps it.
    private func flushOpenDrafts() {
        let you = lines.youVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !you.isEmpty { commit(you, isFinal: true, speaker: .you) }
        let meeting = lines.meetingVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        if !meeting.isEmpty { commit(meeting, isFinal: true, speaker: .meeting) }
        if !lines.youPeerVolatile.isEmpty {
            commitLane(lines.youPeerVolatile, speaker: .you,
                       lane: lines.youPeerName ?? "Extra", clearDraft: false)
            clearPeerDraft(.you)
        }
        if !lines.meetingPeerVolatile.isEmpty {
            commitLane(lines.meetingPeerVolatile, speaker: .meeting,
                       lane: lines.meetingPeerName ?? "Extra", clearDraft: false)
            clearPeerDraft(.meeting)
        }
    }

    private func setPeerDraft(_ text: String, speaker: Speaker, lane: String) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let correct { trimmed = correct(trimmed) }
        guard !trimmed.isEmpty else { return }
        if speaker == .you {
            lines.youPeerVolatile = trimmed
            lines.youPeerName = lane
        } else {
            lines.meetingPeerVolatile = trimmed
            lines.meetingPeerName = lane
        }
    }

    private func clearPeerDraft(_ speaker: Speaker) {
        if speaker == .you {
            lines.youPeerVolatile = ""
            lines.youPeerName = nil
        } else {
            lines.meetingPeerVolatile = ""
            lines.meetingPeerName = nil
        }
    }

    private func resetTranscripts() {
        lines.entries = []
        lines.youVolatile = ""
        lines.meetingVolatile = ""
        lines.meetingVolatileSpeaker = nil
        lines.youPeerVolatile = ""
        lines.youPeerName = nil
        lines.meetingPeerVolatile = ""
        lines.meetingPeerName = nil
        lines.youPhases = []
        lines.meetingPhases = []
        meetingTurnStart = nil
        lines.localUserName = nil
        localNameTally = [:]
        youTurnStart = nil
        youClosed = ""
        youClosedAt = nil
        notes = ""
        recentMeeting = []
    }

    private func applyMic(_ text: String, _ isFinal: Bool) {
        if micTranscriptionGate.isSuppressing {
            lines.youVolatile = ""
            youTurnStart = nil
            if isFinal {
                youClosed = ""
                youClosedAt = nil
            }
            return
        }
        commit(text, isFinal: isFinal, speaker: .you)
    }

    private func applySystem(_ text: String, _ isFinal: Bool) {
        commit(text, isFinal: isFinal, speaker: .meeting)
    }

    /// A lane's own line. Each finished stretch is its own bubble, under the person's name.
    private func commitLane(_ text: String, speaker: Speaker, lane _: String,
                            spokenAt: TimeInterval? = nil, spokenEnd: TimeInterval? = nil,
                            clearDraft: Bool) {
        var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let correct { trimmed = correct(trimmed) }
        guard !trimmed.isEmpty else { return }
        if speaker == .you, micTranscriptionGate.isSuppressing {
            if clearDraft {
                lines.youVolatile = ""
                youTurnStart = nil
            }
            return
        }
        let now = Date()
        if !peerLocaleIDs.isEmpty {
            if speaker == .you, let spokenAt, let spokenEnd {
                let fraction = playbackWave.echoFraction(from: spokenAt, to: spokenEnd)
                let decision = fraction >= 0.6 ? "drop" : "keep"
                captureLog(String(format: "wave echo %.0f%% %@", fraction * 100, decision))
                if fraction >= 0.6 {
                    if clearDraft {
                        lines.youVolatile = ""
                        youTurnStart = nil
                    }
                    return
                }
            }
        } else if speaker == .meeting {
            rememberMeetingLine(trimmed, at: now)
            discardEchoedYouDraft()
        } else if isMicEcho(trimmed) {
            if clearDraft {
                lines.youVolatile = ""
                youTurnStart = nil
            }
            return
        }
        let origin = startedAt ?? now
        let when = (spokenAt ?? .infinity) < 100_000 ? origin.addingTimeInterval(spokenAt ?? 0) : now
        let name = personName(for: speaker, around: when)
        let piece = SpokenPiece(text: trimmed, spokenAt: spokenAt ?? 0)
        lines.entries.append(TranscriptEntry(
            speaker: speaker, text: trimmed, date: now, speakerName: name,
            startedAt: when, pieces: [piece]
        ))
        guard clearDraft else { return }
        if speaker == .you {
            lines.youVolatile = ""
            youTurnStart = nil
        } else {
            lines.meetingVolatile = ""
            meetingTurnStart = nil
        }
    }

    /// The person speaking. Your account name on your side. A Meet tile on the meeting
    /// side, when one is on screen. A played clip has no tile, so that side stays unnamed.
    private func personName(for speaker: Speaker, around now: Date) -> String? {
        if speaker == .you {
            if lines.localUserName == nil {
                lines.localUserName = accountFullName()
            }
            return lines.localUserName
        }
        let mine = lines.localUserName ?? accountFullName()
        if let fromTile = MeetRecordingTreeLog.shared.remoteName(
            from: now.addingTimeInterval(-3), to: now, excluding: mine) {
            return fromTile
        }
        let resolved = speakerMonitor.timeline.dominantName(
            from: now.addingTimeInterval(-3), to: now, pad: 0.4, minShare: 0.6, minSamples: 1)
        return resolved == mine ? nil : resolved
    }

    private func commit(_ text: String, isFinal: Bool, speaker: Speaker) {
        // Mute cuts this side for every meeting app. Audio already in the
        // recognizer must not land as you once the mic is suppressed.
        if speaker == .you, micTranscriptionGate.isSuppressing {
            lines.youVolatile = ""
            youTurnStart = nil
            if isFinal {
                youClosed = ""
                youClosedAt = nil
            }
            return
        }
        if isFinal {
            var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if let correct { trimmed = correct(trimmed) }
            if !trimmed.isEmpty {
                let now = Date()
                if speaker == .meeting {
                    rememberMeetingLine(trimmed, at: now)
                } else if micDraftMatchesCall() || isMicEcho(trimmed) {
                    // Backward case: this "You" line matches meeting audio already
                    // seen — speaker echo. Drop it, don't commit.
                    lines.youVolatile = ""
                    youClosed = ""
                    youClosedAt = nil
                    return
                }
                // Someone else spoke while your microphone was still open.
                // Close the words already heard so the rest starts a new bubble
                // after them, instead of one line that swallows the middle.
                if speaker == .meeting {
                    closeYouDraftForInterruption(at: now)
                }
                // Resolve who was on-screen speaking over the turn's span. For a
                // meeting turn that's the remote participant — never you, even if
                // your own tile was the marked one. For a "You" turn we take the
                // name the app puts on your tile, or vote on what glowed.
                let turnStart: Date
                let name: String?
                if speaker == .meeting {
                    turnStart = meetingTurnStart ?? now
                    let mine = lines.localUserName ?? accountFullName()
                    let fromTile = MeetRecordingTreeLog.shared.remoteName(
                        from: turnStart, to: now, excluding: mine)
                    if let fromTile {
                        name = fromTile
                    } else {
                        let resolved = speakerMonitor.timeline.dominantName(
                            from: turnStart, to: now, pad: 0.4, minShare: 0.6, minSamples: 1)
                        name = resolved == mine ? nil : resolved
                    }
                } else {
                    turnStart = youTurnStart ?? now
                    // The highlighted tile is whoever is talking in the call.
                    // On Meet that is often not you, so it must not become your name.
                    let account = accountFullName()
                    let namedSelf = speakerMonitor.provider == .microsoftTeams
                        ? speakerMonitor.localName : nil
                    let mine = namedSelf ?? account
                    if let mine, mine != lines.localUserName {
                        lines.localUserName = mine
                        backfillLocalName()
                    } else if lines.localUserName == nil {
                        lines.localUserName = account
                    }
                    name = lines.localUserName
                }

                let spoken: String
                let pieceStart: Date
                if speaker == .you, !youClosed.isEmpty {
                    spoken = remainderAfterClosedYou(trimmed)
                    pieceStart = youClosedAt ?? now
                    youClosed = ""
                    youClosedAt = nil
                    guard !spoken.isEmpty else {
                        lines.youVolatile = ""
                        youTurnStart = nil
                        return
                    }
                } else {
                    spoken = trimmed
                    pieceStart = turnStart
                }

                if shouldJoin(speaker, name: name) {
                    lines.entries[entries.count - 1].text += " " + spoken
                    lines.entries[entries.count - 1].date = now
                } else {
                    lines.entries.append(TranscriptEntry(speaker: speaker, text: spoken,
                                                   date: now, speakerName: name,
                                                   startedAt: pieceStart))
                }
            }
            switch speaker {
            case .you:
                lines.youVolatile = ""
                youTurnStart = nil
            case .meeting:
                lines.meetingVolatile = ""
                meetingTurnStart = nil
            }
        } else {
            let draft = correct?(text) ?? text
            switch speaker {
            case .you:
                // Suppress the live draft too so an echo never even flashes.
                let cleaned = isMicEcho(text) ? "" : draft
                if lines.youVolatile.isEmpty, !cleaned.isEmpty { youTurnStart = Date() }
                lines.youVolatile = cleaned
            case .meeting:
                if lines.meetingVolatile.isEmpty, !draft.isEmpty { meetingTurnStart = Date() }
                lines.meetingVolatile = draft
                let mine = lines.localUserName ?? accountFullName()
                lines.meetingVolatileSpeaker = MeetRecordingTreeLog.shared.currentRemoteName(excluding: mine)
                    ?? speakerMonitor.timeline.currentName()
            }
        }
    }

    private var breakLinesOnPause: Bool {
        UserDefaults.standard.bool(forKey: AppSettings.transcriptBreakLinesKey)
    }

    /// Same speaker continues in one bubble, unless each pause should stay its own line.
    private func shouldJoin(_ speaker: Speaker, name: String?) -> Bool {
        guard !breakLinesOnPause else { return false }
        guard let last = entries.last, last.speaker == speaker,
              last.speakerName == name else { return false }
        return true
    }

    /// Writes the microphone words heard so far, because another person has
    /// started. The recognizer will repeat those words in its later final.
    private func closeYouDraftForInterruption(at now: Date) {
        // The meeting line was just stored. A mic draft of that playback must
        // not be filed as you. This is the same mic for Meet, Teams, and Zoom.
        discardEchoedYouDraft()
        let draft = lines.youVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { return }
        let already = youClosed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard draft.count > already.count else { return }
        let piece = remainderAfterClosedYou(draft)
        guard !piece.isEmpty else { return }
        let start = youClosedAt ?? youTurnStart ?? now
        let name = lines.localUserName
        if shouldJoin(.you, name: name),
           let last = entries.last,
           now.timeIntervalSince(last.date) < 1.5, youClosed.isEmpty {
            lines.entries[entries.count - 1].text += " " + piece
            lines.entries[entries.count - 1].date = now
        } else {
            lines.entries.append(TranscriptEntry(speaker: .you, text: piece,
                                           date: now, speakerName: name,
                                           startedAt: start))
        }
        youClosed = draft
        youClosedAt = now
        youTurnStart = now
    }

    private func remainderAfterClosedYou(_ text: String) -> String {
        let already = youClosed.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !already.isEmpty else { return text }
        if text.hasPrefix(already) {
            return String(text.dropFirst(already.count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if already.hasPrefix(text) { return "" }
        return text
    }

    /// True when most of this microphone stretch is the call, not the user.
    private func micMatchesCall(_ span: (start: TimeInterval, end: TimeInterval)) -> Bool {
        let fraction = playbackWave.echoFraction(from: span.start, to: span.end)
        guard fraction >= 0.6 else { return false }
        captureLog(String(format: "wave echo %.0f%% drop", fraction * 100))
        return true
    }

    private func micDraftMatchesCall() -> Bool {
        guard let span = micAudioSpan else { return false }
        return micMatchesCall(span)
    }

    /// Drops a microphone draft that is only the speakers, or anything still
    /// held once the mic is muted. Real speech that does not match the call stays.
    private func discardEchoedYouDraft() {
        if micTranscriptionGate.isSuppressing || micDraftMatchesCall() {
            lines.youVolatile = ""
            youTurnStart = nil
            youClosed = ""
            youClosedAt = nil
            return
        }
        let draft = lines.youVolatile.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !draft.isEmpty else { return }
        let piece = remainderAfterClosedYou(draft)
        guard isMicEcho(draft) || (!piece.isEmpty && isMicEcho(piece)) else { return }
        lines.youVolatile = ""
        youTurnStart = nil
        youClosed = ""
        youClosedAt = nil
    }

    /// Keeps the system line when the mic also heard that playback. A mic bubble
    /// already on screen is removed when most of its words are in this line.
    private func rememberMeetingLine(_ text: String, at now: Date) {
        let mtokens = Self.tokens(text)
        recentMeeting.append(RecentLine(tokens: mtokens, date: now))
        recentMeeting.removeAll { now.timeIntervalSince($0.date) > echoWindow }
        guard !usingVoiceProcessing else { return }
        let echoIndexes = entries.indices.filter { index in
            let entry = entries[index]
            guard entry.speaker == .you,
                  now.timeIntervalSince(entry.date) <= echoWindow else { return false }
            let youTokens = Self.tokens(entry.text)
            return youTokens.count >= minEchoWords
                && youTokens.count <= mtokens.count
                && Self.isEcho(youTokens, of: mtokens)
        }
        for index in echoIndexes.reversed() {
            lines.entries.remove(at: index)
        }
    }

    /// True when a "You" line looks like speaker echo of the meeting audio. Only
    /// used when real AEC isn't active. Compares against recent finalized meeting
    /// lines AND the still-in-progress meeting draft.
    private func isMicEcho(_ text: String) -> Bool {
        guard !usingVoiceProcessing else { return false }
        let candidate = Self.tokens(text)
        guard candidate.count >= minEchoWords else { return false }
        if Self.isEcho(candidate, of: Self.tokens(lines.meetingVolatile)) { return true }
        let now = Date()
        for line in recentMeeting where now.timeIntervalSince(line.date) <= echoWindow {
            if Self.isEcho(candidate, of: line.tokens) { return true }
        }
        return false
    }

    /// Lowercased alphanumeric word tokens.
    private static func tokens(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// True when most of `candidate`'s words appear in `source` (echo overlap).
    /// True when `candidate` looks like a re-transcription of `source` rather than
    /// someone independently saying similar words.
    ///
    /// Echo repeats the same words in the same order, so this matches on ordered
    /// overlap, and then asks for one of two kinds of corroboration: a long
    /// verbatim run, which nothing but a re-transcription produces, or a couple of
    /// distinctive words in common for shorter fragments. The bar is deliberately
    /// high because the cost is asymmetric — a missed echo leaves a duplicate
    /// bubble the user can see and delete, while a false match silently erases
    /// something they really said. Two people both saying "hello hello, this is a
    /// test" must not qualify.
    private static func isEcho(_ candidate: [String], of source: [String]) -> Bool {
        if isLooseFragment(candidate, of: source) { return true }
        guard !candidate.isEmpty, !source.isEmpty else { return false }
        let ratio = Double(longestCommonRun(candidate, source)) / Double(candidate.count)
        guard ratio >= 0.8 else { return false }
        if ratio >= 0.9, candidate.count >= 8 { return true }
        let sourceDistinctive = Set(source.filter(isDistinctive))
        let shared = Set(candidate.filter(isDistinctive)).intersection(sourceDistinctive)
        if shared.count >= 2 { return true }
        // A shorter near-verbatim repeat, as long as one uncommon word is shared.
        // Filler such as "hello, this is a test" still does not qualify.
        return ratio >= 0.9 && shared.count >= 1
    }

    /// A short mic line that is only a piece of a longer meeting line, allowing
    /// one misheard word such as "glimse" for "glimpse".
    private static func isLooseFragment(_ candidate: [String], of source: [String]) -> Bool {
        guard (3...14).contains(candidate.count), source.count >= candidate.count else { return false }
        var index = 0
        var misses = 0
        for word in candidate {
            var found = false
            while index < source.count {
                let other = source[index]
                index += 1
                if other == word || softSame(word, other) {
                    found = true
                    break
                }
            }
            if !found { misses += 1 }
            if misses > 1 { return false }
        }
        return true
    }

    private static func softSame(_ word: String, _ other: String) -> Bool {
        guard word.count >= 5, other.count >= 5 else { return false }
        return word.prefix(4) == other.prefix(4)
    }

    /// Words common enough that two people saying them proves nothing.
    private static let fillerWords: Set<String> = [
        "hello", "hallo", "yeah", "yes", "okay", "sure", "right", "thanks",
        "sorry", "just", "like", "this", "that", "there", "here", "what",
        "when", "then", "well", "with", "your", "youre", "were", "test",
        "testing", "talking", "hear", "know", "think", "really", "again",
    ]

    private static func isDistinctive(_ token: String) -> Bool {
        token.count >= 4 && !fillerWords.contains(token)
    }

    /// Length of the longest subsequence of `candidate` appearing in `source` in
    /// the same order.
    private static func longestCommonRun(_ candidate: [String], _ source: [String]) -> Int {
        var previous = [Int](repeating: 0, count: source.count + 1)
        var current = previous
        for candidateIndex in 1...candidate.count {
            for sourceIndex in 1...source.count {
                current[sourceIndex] = candidate[candidateIndex - 1] == source[sourceIndex - 1]
                    ? previous[sourceIndex - 1] + 1
                    : max(previous[sourceIndex], current[sourceIndex - 1])
            }
            previous = current
        }
        return previous[source.count]
    }

    // MARK: - Output volume compensation (AEC ducking offset)

    private func boostOutputVolume() {
        guard boostedDevice == nil,
              let device = Self.defaultOutputDevice(),
              let current = Self.outputVolume(of: device) else { return }
        boostedDevice = device
        preBoostVolume = current
        Self.setOutputVolume(min(1.0, current + volumeBoost), on: device)
    }

    private func restoreOutputVolume() {
        if let device = boostedDevice, let volume = preBoostVolume {
            Self.setOutputVolume(volume, on: device)
        }
        boostedDevice = nil
        preBoostVolume = nil
    }

    private static func defaultOutputDevice() -> AudioDeviceID? {
        var deviceID = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        return status == noErr && deviceID != 0 ? deviceID : nil
    }

    private static func volumeAddress() -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain)
    }

    private static func outputVolume(of device: AudioDeviceID) -> Float? {
        var address = volumeAddress()
        guard AudioObjectHasProperty(device, &address) else { return nil }
        var volume = Float(0)
        var size = UInt32(MemoryLayout<Float>.size)
        let status = AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume)
        return status == noErr ? volume : nil
    }

    private static func setOutputVolume(_ volume: Float, on device: AudioDeviceID) {
        var address = volumeAddress()
        guard AudioObjectHasProperty(device, &address) else { return }
        var settable = DarwinBoolean(false)
        guard AudioObjectIsPropertySettable(device, &address, &settable) == noErr,
              settable.boolValue else { return }
        var value = max(0, min(1, volume))
        let size = UInt32(MemoryLayout<Float>.size)
        AudioObjectSetPropertyData(device, &address, 0, nil, size, &value)
    }

    // MARK: - Permissions

    /// System audio needs Screen Recording. A rebuilt dev app loses that grant
    /// until it is turned on again, and the failure used to vanish into a
    /// status string nothing on screen reads.
    private func ensureScreenCapture() throws {
        if CGPreflightScreenCaptureAccess() { return }
        _ = CGRequestScreenCaptureAccess()
        guard CGPreflightScreenCaptureAccess() else {
            throw NSError(
                domain: "Thread", code: 2,
                userInfo: [NSLocalizedDescriptionKey:
                    "Screen Recording is off for Thread Dev. Turn it on in System Settings, then start again."])
        }
    }

    private func captureLog(_ line: String) {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("thread-capture-log.txt")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "[\(stamp)] \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            handle.seekToEndOfFile()
            handle.write(data)
        } else {
            try? data.write(to: url)
        }
    }

    private func requestPermissions() async -> Bool {
        let micGranted = await AVCaptureDevice.requestAccess(for: .audio)
        if STTRouting.usesOpenAI {
            return micGranted
        }
        let speechGranted = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
        return micGranted && speechGranted
    }

}

/// Loudness shape of the mic and of system audio, on one clock.
/// Loudness of the microphone and of the call. A short slice of the microphone
/// is playback only when the call is clearly loud there and the shapes match.
/// A quiet call, or a louder microphone, is kept.
final class PlaybackWave: @unchecked Sendable {
    enum Source { case mic, system }

    struct Match {
        var score: Float
        var delay: TimeInterval
        var margin: Float
        var aligned: Bool
    }

    private let lock = NSLock()
    private let rate = 100.0
    private let keep = 12_000
    private var active = false
    private var mic: [Float] = []
    private var system: [Float] = []
    private var micBase = 0.0
    private var systemBase = 0.0
    private var micZero: Double?
    private var micCarry: Float = 0
    private var micCarryCount = 0
    private var systemCarry: Float = 0
    private var systemCarryCount = 0

    func setActive(_ on: Bool) {
        lock.lock()
        active = on
        mic.removeAll(keepingCapacity: true)
        system.removeAll(keepingCapacity: true)
        micBase = 0
        systemBase = 0
        micZero = nil
        micCarry = 0
        micCarryCount = 0
        systemCarry = 0
        systemCarryCount = 0
        lock.unlock()
    }

    func append(_ buffer: AVAudioPCMBuffer, source: Source) {
        let frames = Int(buffer.frameLength)
        let sampleRate = buffer.format.sampleRate
        guard frames > 0, sampleRate > 0 else { return }
        let magnitudes = monoMagnitudes(buffer)
        let now = CACurrentMediaTime()
        let start = now - (Double(frames) / sampleRate)
        lock.lock()
        defer { lock.unlock() }
        guard active else { return }
        if source == .mic, micZero == nil { micZero = start }
        var carry = source == .mic ? micCarry : systemCarry
        var count = source == .mic ? micCarryCount : systemCarryCount
        let hop = max(Int(sampleRate / rate), 1)
        var cursor = start
        for sample in magnitudes {
            carry += sample
            count += 1
            cursor += 1.0 / sampleRate
            if count >= hop {
                write(carry / Float(count), at: cursor, source: source)
                carry = 0
                count = 0
            }
        }
        if source == .mic {
            micCarry = carry
            micCarryCount = count
        } else {
            systemCarry = carry
            systemCarryCount = count
        }
    }

    /// `from` and `to` are seconds on the mic recorder's clock.
    func match(from start: TimeInterval, to end: TimeInterval) -> Match {
        let none = Match(score: 0, delay: 0, margin: 0, aligned: false)
        lock.lock()
        let zero = micZero
        let span = end - start
        guard let zero, span >= 0.4 else {
            lock.unlock()
            return none
        }
        let wallStart = zero + start
        let wallEnd = zero + end
        let micSlice = read(mic, base: micBase, from: wallStart, to: wallEnd)
        var best: Float = -1
        var bestDelay = 0.0
        var scores: [Float] = []
        var delay = -0.15
        while delay <= 0.40 {
            let other = read(system, base: systemBase, from: wallStart - delay, to: wallEnd - delay)
            let score = pearson(micSlice, other)
            scores.append(score)
            if score > best {
                best = score
                bestDelay = delay
            }
            delay += 0.01
        }
        let systemLevel = mean(read(system, base: systemBase, from: wallStart - 0.15, to: wallEnd))
        lock.unlock()
        let sorted = scores.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        let margin = best - median
        let aligned = best >= 0.45 && margin >= 0.12 && systemLevel > 0.004
        return Match(score: best, delay: bestDelay, margin: margin, aligned: aligned)
    }

    /// The newest microphone slice is the call. A quiet call is not.
    /// A louder microphone is the user, and it is kept.
    func latestIsEcho() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard active, mic.count >= 20 else { return false }
        let end = micBase + Double(mic.count) / rate
        return sliceIsEcho(from: end - 0.40, to: end)
    }

    /// Share of this span whose slices are the call. `from` and `to` are seconds
    /// on the mic recorder's clock.
    func echoFraction(from start: TimeInterval, to end: TimeInterval) -> Float {
        lock.lock()
        defer { lock.unlock() }
        guard let zero = micZero, end - start >= 0.4 else { return 0 }
        var cursor = zero + start
        let wallEnd = zero + end
        var echoes = 0
        var total = 0
        while cursor < wallEnd {
            let sliceEnd = min(cursor + 0.40, wallEnd)
            if sliceEnd - cursor >= 0.30 {
                total += 1
                if sliceIsEcho(from: cursor, to: sliceEnd) { echoes += 1 }
            }
            cursor += 0.20
        }
        guard total > 0 else { return 0 }
        return Float(echoes) / Float(total)
    }

    /// Caller holds the lock. The call must be clearly loud. A quiet floor is not
    /// enough, and a microphone louder than the call is the user.
    private func sliceIsEcho(from start: Double, to end: Double) -> Bool {
        let micSlice = read(mic, base: micBase, from: start, to: end)
        guard micSlice.count >= 20 else { return false }
        let micLevel = mean(micSlice)
        let systemLevel = mean(read(system, base: systemBase, from: start - 0.15, to: end))
        guard systemLevel >= 0.02 else { return false }
        guard micLevel <= systemLevel * 1.6 else { return false }
        var best: Float = -1
        var scores: [Float] = []
        var delay = -0.15
        while delay <= 0.40 {
            let other = read(system, base: systemBase, from: start - delay, to: end - delay)
            let score = pearson(micSlice, other)
            scores.append(score)
            if score > best { best = score }
            delay += 0.02
        }
        let sorted = scores.sorted()
        let median = sorted.isEmpty ? 0 : sorted[sorted.count / 2]
        return best >= 0.45 && (best - median) >= 0.12
    }

    private func write(_ value: Float, at time: Double, source: Source) {
        if source == .mic {
            store(&mic, base: &micBase, value: value, at: time)
        } else {
            store(&system, base: &systemBase, value: value, at: time)
        }
    }

    private func store(_ samples: inout [Float], base: inout Double, value: Float, at time: Double) {
        if samples.isEmpty {
            base = time
            samples.append(value)
            return
        }
        let index = Int(((time - base) * rate).rounded())
        if index < 0 { return }
        if index > samples.count + Int(rate) {
            base = time
            samples = [value]
            return
        }
        while samples.count <= index { samples.append(0) }
        samples[index] = value
        if samples.count > keep {
            let drop = keep / 3
            samples.removeFirst(drop)
            base += Double(drop) / rate
        }
    }

    private func read(_ samples: [Float], base: Double, from start: Double, to end: Double) -> [Float] {
        guard end > start, !samples.isEmpty else { return [] }
        let first = Int(((start - base) * rate).rounded())
        let last = Int(((end - base) * rate).rounded())
        guard last > first else { return [] }
        var slice: [Float] = []
        slice.reserveCapacity(last - first)
        for index in first..<last {
            if index >= 0, index < samples.count {
                slice.append(samples[index])
            } else {
                slice.append(0)
            }
        }
        return slice
    }

    private func pearson(_ left: [Float], _ right: [Float]) -> Float {
        let count = min(left.count, right.count)
        guard count >= 20 else { return 0 }
        var meanLeft: Float = 0
        var meanRight: Float = 0
        for index in 0..<count {
            meanLeft += left[index]
            meanRight += right[index]
        }
        meanLeft /= Float(count)
        meanRight /= Float(count)
        var dot: Float = 0
        var leftEnergy: Float = 0
        var rightEnergy: Float = 0
        for index in 0..<count {
            let a = left[index] - meanLeft
            let b = right[index] - meanRight
            dot += a * b
            leftEnergy += a * a
            rightEnergy += b * b
        }
        let denom = (leftEnergy * rightEnergy).squareRoot()
        guard denom > 1e-6 else { return 0 }
        return dot / denom
    }

    private func mean(_ values: [Float]) -> Float {
        guard !values.isEmpty else { return 0 }
        return values.reduce(0, +) / Float(values.count)
    }

    private func monoMagnitudes(_ buffer: AVAudioPCMBuffer) -> [Float] {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return [] }
        var mixed = [Float](repeating: 0, count: frames)
        let scale = 1 / Float(channels)
        if let data = buffer.floatChannelData {
            for channel in 0..<channels {
                let samples = data[channel]
                for index in 0..<frames {
                    mixed[index] += abs(samples[index]) * scale
                }
            }
            return mixed
        }
        if let data = buffer.int16ChannelData {
            let unit = scale / Float(Int16.max)
            for channel in 0..<channels {
                let samples = data[channel]
                for index in 0..<frames {
                    mixed[index] += abs(Float(samples[index])) * unit
                }
            }
        }
        return mixed
    }
}

// MARK: - SCStreamOutput / SCStreamDelegate

extension AudioCaptureController: SCStreamOutput, SCStreamDelegate {

    nonisolated func stream(_ stream: SCStream,
                            didOutputSampleBuffer sampleBuffer: CMSampleBuffer,
                            of type: SCStreamOutputType) {
        guard type == .audio else { return }
        let started = CACurrentMediaTime()
        guard sampleBuffer.isValid else {
            TranscriptionDiagnostics.shared.recordCaptureFailure(
                source: .system, reason: "invalid_sample_buffer")
            return
        }
        guard let pcm = sampleBuffer.makePCMBuffer() else {
            TranscriptionDiagnostics.shared.recordCaptureFailure(
                source: .system, reason: "pcm_conversion_failed")
            return
        }
        // Feed off the main actor (see TranscriberBox / micBox note).
        playbackWave.append(pcm, source: .system)
        systemBox.feed(pcm)
        TranscriptionDiagnostics.shared.recordCaptureCallback(
            source: .system,
            frames: Int(pcm.frameLength),
            sampleRate: pcm.format.sampleRate,
            workMS: (CACurrentMediaTime() - started) * 1_000
        )
    }

    nonisolated func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in
            let message = error.localizedDescription
            self.captureLog("system audio stopped: \(message)")
            self.statusMessage = "System audio stopped: \(message)"
            self.isRunning = false
            self.finishCapture(persist: true)
        }
    }
}
