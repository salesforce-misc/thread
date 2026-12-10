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
#if DEBUG
import OSLog
#endif

/// Lock-guarded because meeting detection runs on a utility queue while audio
/// taps read the decision from Core Audio's realtime callback.
final class MicrophoneTranscriptionGate: @unchecked Sendable {
    enum Decision: Equatable {
        case allow
        case hold
        case suppress
    }

    private let lock = NSLock()
    private let feed: @Sendable (AVAudioPCMBuffer) -> Void
    private var decision: Decision = .allow
    private var heldBuffers: [AVAudioPCMBuffer] = []
    private var heldDuration: TimeInterval = 0
    private let maximumHeldDuration: TimeInterval = 1.25

    init(feed: @escaping @Sendable (AVAudioPCMBuffer) -> Void) {
        self.feed = feed
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        if decision == .suppress {
            lock.unlock()
            return
        }
        if decision == .hold {
            if heldDuration < maximumHeldDuration, let copy = Self.copy(buffer) {
                heldBuffers.append(copy)
                heldDuration += TimeInterval(copy.frameLength) / copy.format.sampleRate
                lock.unlock()
                return
            }
            // The mute check is still running. Keeping this pause any longer
            // drops the rest of the recording, which is what left the note empty.
            let batch = heldBuffers
            heldBuffers.removeAll(keepingCapacity: true)
            heldDuration = 0
            decision = .allow
            lock.unlock()
            for held in batch { feed(held) }
            feed(buffer)
            return
        }
        lock.unlock()
        feed(buffer)
    }

    var isSuppressing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return decision == .suppress
    }

    func setDecision(_ value: Decision) {
        lock.lock()
        let shouldRelease = decision == .hold && value == .allow
        if !shouldRelease, value != decision {
            heldBuffers.removeAll(keepingCapacity: true)
            heldDuration = 0
            decision = value
        }
        lock.unlock()

        guard shouldRelease else { return }

        // Keep the gate in `.hold` while draining. Any live buffers arriving
        // during release join the next batch, so they cannot overtake the audio
        // captured just before the decision became known.
        while true {
            lock.lock()
            let batch = heldBuffers
            heldBuffers.removeAll(keepingCapacity: true)
            heldDuration = 0
            if batch.isEmpty {
                decision = .allow
                lock.unlock()
                return
            }
            lock.unlock()
            for buffer in batch {
                feed(buffer)
            }
        }
    }

    func reset() {
        lock.lock()
        decision = .allow
        heldBuffers.removeAll(keepingCapacity: true)
        heldDuration = 0
        lock.unlock()
    }

    private static func copy(
        _ source: AVAudioPCMBuffer
    ) -> AVAudioPCMBuffer? {
        guard let destination = AVAudioPCMBuffer(
            pcmFormat: source.format,
            frameCapacity: source.frameLength
        ) else { return nil }
        destination.frameLength = source.frameLength

        let sourceBuffers = UnsafeMutableAudioBufferListPointer(
            UnsafeMutablePointer(mutating: source.audioBufferList)
        )
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(
            destination.mutableAudioBufferList
        )
        guard sourceBuffers.count == destinationBuffers.count else {
            return nil
        }
        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData else {
                return nil
            }
            let byteCount = min(
                Int(sourceBuffers[index].mDataByteSize),
                Int(destinationBuffers[index].mDataByteSize)
            )
            memcpy(destinationData, sourceData, byteCount)
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        return destination
    }
}

/// Follows Google Meet, Zoom Web, Microsoft Teams Web, and the Zoom/Teams apps
/// through macOS Accessibility. It never clicks or modifies another app.
/// Unknown/no meeting always fails open so Thread does not silently lose speech.
final class BrowserMeetingMuteMonitor: @unchecked Sendable {
    private enum Provider {
        case googleMeet
        case zoomWeb
        case teamsWeb
        case zoomDesktop
        case teamsDesktop
    }

    private struct WindowResult {
        var googleMeetTabCount = 0
        var zoomNamedTabCount = 0
        var teamsNamedTabCount = 0
        var microphoneRecordingTabSignatures: Set<String> = []
        var googleMuteStates: Set<Bool> = []
        var zoomMuteStates: Set<Bool> = []
        var teamsMuteStates: Set<Bool> = []
        var foundTeamsMuteControl = false
        var foundTeamsUnmuteControl = false

        var hasMeeting: Bool {
            googleMeetTabCount > 0
                || zoomNamedTabCount > 0
                || teamsNamedTabCount > 0
                || !googleMuteStates.isEmpty
                || !zoomMuteStates.isEmpty
                || !teamsMuteStates.isEmpty
        }
    }

    private struct ZoomDesktopResult {
        var meetingHostCount = 0
        var muteStates: Set<Bool> = []

        var isPresent: Bool {
            meetingHostCount > 0 || !muteStates.isEmpty
        }
    }

    private struct TeamsDesktopResult {
        var meetingWindowCount = 0
        var muteStates: Set<Bool> = []

        var isPresent: Bool {
            meetingWindowCount > 0 || !muteStates.isEmpty
        }
    }

    private let gate: MicrophoneTranscriptionGate
    private let queue = DispatchQueue(
        label: "com.thread.google-meet-mute",
        qos: .utility
    )
    private var timer: DispatchSourceTimer?
    private var nextScan = DispatchTime.now()
    private var meetingPresent = false
    private var activeProvider: Provider?
    /// Chrome, Safari, or Firefox, when the locked call is a Meet in that browser.
    /// Looking at Thread re-reads only this browser.
    private var lockedMeetBrowser: String?
    private var zoomTabSignature: String?
    private var teamsTabSignature: String?
    private var lastKnownMuted: Bool?
    private var recordingActive = false
    private var currentDecision: MicrophoneTranscriptionGate.Decision = .allow
    private var lastScanAt: DispatchTime?
    private var holdGeneration = 0
    private var holdTimedOut = false
    private var preparedBrowsers: Set<pid_t> = []
    /// Firefox mute runs off the queue that pauses the microphone. A walk of
    /// that page on the pause queue used to finish after the recording ended.
    private let firefoxQueue = DispatchQueue(label: "com.thread.firefox-mute", qos: .utility)
    private var firefoxScanQueued = false
    private var firefoxPrepared: Set<pid_t> = []
    /// The latest mute answer from the Meet page itself.
    private var pageMuted: Bool?
    private var pageAt: Date?
    private var pageReadQueued = false
    #if DEBUG
    /// Meet's own mute flag, posted by the Chrome extension. Fresh reports win
    /// over the accessibility guess.
    private var extensionMuted: Bool?
    private var extensionAt: Date?
    private var extensionBridge: MeetMuteBridge?
    #endif

    #if DEBUG
    private let logger = Logger(
        subsystem: "com.thread.app.dev",
        category: "MeetMute"
    )
    #endif

    init(gate: MicrophoneTranscriptionGate) {
        self.gate = gate
    }

    func start() {
        queue.async { [weak self] in
            self?.startOnQueue()
        }
    }

    func beginRecording() {
        queue.async { [weak self] in
            guard let self else { return }
            recordingActive = true
            holdTimedOut = false
            schedulePageMuteRead()
            if applyFreshPageMute() { return }
            if applyFreshExtensionMute() { return }

            // A note by itself is not a call. Don't reuse a mute decision, and
            // don't pause the mic, unless a meeting app is the one in front.
            if !Self.meetingAppIsFront {
                currentDecision = .allow
                gate.setDecision(.allow)
                clearMeeting()
                return
            }

            if let lastScanAt,
               DispatchTime.now().uptimeNanoseconds
                - lastScanAt.uptimeNanoseconds
                <= 4_000_000_000 {
                applyDecision(currentDecision)
                if currentDecision == .hold {
                    scheduleHoldTimeout()
                }
                return
            }

            currentDecision = .hold
            gate.setDecision(.hold)
            scheduleHoldTimeout()
            scanChrome()
            scheduleFirefoxMuteScan()
        }
    }

    func endRecording() {
        queue.async { [weak self] in
            guard let self else { return }
            recordingActive = false
            holdGeneration += 1
            holdTimedOut = false
            gate.reset()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            timer?.cancel()
            timer = nil
            recordingActive = false
            holdGeneration += 1
            gate.reset()
            clearMeeting()
        }
    }

    /// Meet's own mute flag, read from the page a few times a second.
    /// A fresh answer wins over the accessibility guess.
    private func applyFreshPageMute() -> Bool {
        guard recordingActive,
              let pageMuted,
              let pageAt,
              Date().timeIntervalSince(pageAt) < 2.5 else { return false }
        meetingPresent = true
        activeProvider = .googleMeet
        lastKnownMuted = pageMuted
        applyDecision(pageMuted ? .suppress : .allow, state: "meet-page")
        return true
    }

    private func schedulePageMuteRead() {
        guard recordingActive, !pageReadQueued else { return }
        if TypingPace.shared.isTyping {
            TypingPace.shared.deliver(coalesce: "mute") { [weak self] in
                self?.schedulePageMuteRead()
            }
            return
        }
        guard !NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.google.Chrome"
        ).isEmpty else { return }
        pageReadQueued = true
        ChromeMeetMuteScript.read { [weak self] answer in
            self?.queue.async {
                guard let self else { return }
                self.pageReadQueued = false
                guard self.recordingActive else { return }
                switch answer {
                case .muted:
                    self.pageMuted = true
                    self.pageAt = Date()
                    MeetPageButton.note(.present)
                case .open:
                    self.pageMuted = false
                    self.pageAt = Date()
                    MeetPageButton.note(.present)
                case .missing:
                    MeetPageButton.note(.missing)
                case .failed:
                    break
                }
                _ = self.applyFreshPageMute()
            }
        }
    }

    /// The extension's mute flag, when it has reported in the last few seconds.
    /// Accessibility scans must not turn the microphone back on over this.
    private func applyFreshExtensionMute() -> Bool {
        #if DEBUG
        guard recordingActive,
              let extensionMuted,
              let extensionAt,
              Date().timeIntervalSince(extensionAt) < 2.5 else { return false }
        meetingPresent = true
        activeProvider = .googleMeet
        lastKnownMuted = extensionMuted
        applyDecision(extensionMuted ? .suppress : .allow, state: "meet-extension")
        return true
        #else
        return false
        #endif
    }

    private func startExtensionBridge() {
        #if DEBUG
        guard extensionBridge == nil else { return }
        let bridge = MeetMuteBridge { [weak self] muted in
            self?.queue.async {
                guard let self else { return }
                self.extensionMuted = muted
                self.extensionAt = Date()
                _ = self.applyFreshExtensionMute()
            }
        }
        extensionBridge = bridge
        bridge.start()
        #endif
    }

    private func startOnQueue() {
        startExtensionBridge()
        guard timer == nil else { return }
        nextScan = .now()
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(
            deadline: .now(),
            repeating: .milliseconds(500),
            leeway: .milliseconds(100)
        )
        source.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = source
        source.resume()
    }

    /// Accessibility is the one unavoidable user-facing requirement. Explain it
    /// once before asking macOS; declining leaves existing transcription intact.
    @MainActor
    func requestAccessIfNeeded() {
        guard !AXIsProcessTrusted() else { return }
        let key = AppSettings.browserMuteAccessibilityPromptedKey
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Follow meeting mute"
        alert.informativeText =
            "Allow Accessibility so Thread can automatically stop transcribing "
            + "your microphone when you mute yourself in Google Meet, Zoom "
            + "Web, Microsoft Teams Web, or the Zoom and Microsoft Teams apps. "
            + "Thread only reads meeting controls and never clicks them."
        alert.addButton(withTitle: "Continue")
        alert.addButton(withTitle: "Not Now")

        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let options = [
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
        ] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    private func tick() {
        let now = DispatchTime.now()
        guard now >= nextScan else { return }

        let frontmostBundleID =
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let trackedAppIsFrontmost =
            frontmostBundleID == "com.google.Chrome"
            || frontmostBundleID == "com.apple.Safari"
            || frontmostBundleID == "org.mozilla.firefox"
            || frontmostBundleID == "us.zoom.xos"
            || frontmostBundleID == "com.microsoft.teams2"
        let delay: DispatchTimeInterval
        if trackedAppIsFrontmost {
            delay = .milliseconds(500)
        } else if meetingPresent {
            delay = .seconds(1)
        } else {
            delay = .seconds(3)
        }
        nextScan = now + delay
        scanChrome()
        if recordingActive { scheduleFirefoxMuteScan() }
    }

    private static var meetingAppIsFront: Bool {
        switch NSWorkspace.shared.frontmostApplication?.bundleIdentifier {
        case "com.google.Chrome", "com.apple.Safari", "org.mozilla.firefox",
             "us.zoom.xos", "com.microsoft.teams2":
            return true
        default:
            return false
        }
    }

    /// Reads Firefox's Meet mic button without touching the queue that pauses
    /// the microphone. One clear label updates mute. No label leaves the mic alone.
    private func scheduleFirefoxMuteScan() {
        guard recordingActive, !firefoxScanQueued else { return }
        // A Meet left open in Firefox must not override the mute button in Chrome.
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        guard front == "org.mozilla.firefox" else { return }
        firefoxScanQueued = true
        firefoxQueue.async { [weak self] in
            let muted = self?.firefoxMuteState()
            self?.queue.async { [weak self] in
                guard let self else { return }
                self.firefoxScanQueued = false
                guard self.recordingActive, let muted else { return }
                if self.applyFreshPageMute() { return }
                if self.applyFreshExtensionMute() { return }
                self.updateKnownState(.googleMeet, muted: muted, meetBrowser: "org.mozilla.firefox")
            }
        }
    }

    private func firefoxMuteState() -> Bool? {
        guard AXIsProcessTrusted() else { return nil }
        guard let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: "org.mozilla.firefox").first else { return nil }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        if firefoxPrepared.insert(running.processIdentifier).inserted {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
        let focused = elementAttribute(app, kAXFocusedWindowAttribute as String)
        let windows = focused.map { [$0] } ?? elementArrayAttribute(app, kAXWindowsAttribute as String)
        var seenMuted: Bool?
        for window in windows {
            guard let muted = firefoxMute(in: window) else { continue }
            if let seenMuted, seenMuted != muted { return nil }
            seenMuted = muted
        }
        return seenMuted
    }

    /// Stops at the first Meet mic label. The page itself is not fully walked.
    private func firefoxMute(in root: AXUIElement) -> Bool? {
        var pending: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < pending.count, index < 800 {
            let (element, depth) = pending[index]
            index += 1
            let role = stringAttribute(element, kAXRoleAttribute as String)
            if role == "AXButton" || role == "AXToggleButton" || role == "AXCheckBox" {
                let description = stringAttribute(element, kAXDescriptionAttribute as String)
                let title = stringAttribute(element, kAXTitleAttribute as String)
                if let muted = googleMuted(element, description: description, title: title) {
                    return muted
                }
            }
            guard depth < 14 else { continue }
            pending.append(contentsOf: elementArrayAttribute(element, kAXChildrenAttribute as String).map {
                ($0, depth + 1)
            })
        }
        return nil
    }

    /// Chrome and Safari windows. Before a meeting is known, the focused window
    /// is enough. Safari needs the same accessibility hint Chrome gets, or its
    /// Meet controls stay out of the tree.
    private func browserWindows(bundleID: String) -> [AXUIElement] {
        guard let running = NSRunningApplication.runningApplications(
            withBundleIdentifier: bundleID
        ).first else { return [] }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        // Once per process. Repeating this, especially the enhanced-UI flag,
        // makes Safari rebuild its page tree and the microphone goes quiet.
        if !preparedBrowsers.contains(running.processIdentifier) {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            preparedBrowsers.insert(running.processIdentifier)
        }
        let allWindows = elementArrayAttribute(app, kAXWindowsAttribute as String)
        let focused = elementAttribute(app, kAXFocusedWindowAttribute as String)
        if !meetingPresent, let focused { return [focused] }
        if !allWindows.isEmpty { return allWindows }
        if let focused { return [focused] }
        return []
    }

    /// `true` when the button is offering to turn the microphone on.
    /// The English sentence wins. The icon name is the same in every language:
    /// `mic_off` is muted, `mic` is open.
    private func googleMuted(
        _ element: AXUIElement,
        description: String?,
        title: String?
    ) -> Bool? {
        func match(_ raw: String?) -> Bool? {
            let label = (raw ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            guard !label.isEmpty else { return nil }
            if label.contains("turn off microphone") { return false }
            if label.contains("turn on microphone") { return true }
            return nil
        }
        if let found = match(description) ?? match(title) { return found }
        return micIconMuted(in: element)
    }

    /// The Meet mic icon's own name. Exact, so "microphone" and a muted tile do not count.
    private func micIconMuted(in root: AXUIElement) -> Bool? {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var sawOpen = false
        while index < queue.count, index < 40 {
            let (element, depth) = queue[index]
            index += 1
            for attribute in [
                kAXValueAttribute as String,
                kAXTitleAttribute as String,
                kAXDescriptionAttribute as String
            ] {
                let text = (stringAttribute(element, attribute) ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased()
                if text == "mic_off" { return true }
                if text == "mic" { sawOpen = true }
            }
            guard depth < 6 else { continue }
            for child in elementArrayAttribute(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
        return sawOpen ? false : nil
    }

    private func controlBlob(
        _ element: AXUIElement,
        description: String?,
        title: String?
    ) -> String {
        var parts = [description, title].compactMap { $0 }
        if let help = stringAttribute(element, "AXHelp") { parts.append(help) }
        if let value = stringAttribute(element, kAXValueAttribute as String) { parts.append(value) }
        return parts
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    private func scanChrome() {
        defer { lastScanAt = .now() }
        if recordingActive { schedulePageMuteRead() }
        if applyFreshPageMute() { return }
        if applyFreshExtensionMute() { return }
        guard AXIsProcessTrusted() else {
            clearMeeting()
            return
        }

        var results: [WindowResult] = []
        // The browser in front is the call. A Safari or Firefox tab left open
        // from another test must not make Chrome's Meet look ambiguous.
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let bundles: [String]
        switch front {
        case "com.google.Chrome": bundles = ["com.google.Chrome"]
        case "com.apple.Safari": bundles = ["com.apple.Safari"]
        case "org.mozilla.firefox": bundles = []
        default:
            // The note is not a meeting app. A call already locked stays locked,
            // and only that app is read again. Anything else in front still
            // means this recording is not that call.
            if Self.isThreadApp(front) {
                keepLockedMeetingWhileThreadIsFront()
                return
            }
            if !Self.meetingAppIsFront {
                clearMeeting()
                return
            }
            bundles = ["com.google.Chrome", "com.apple.Safari"]
        }
        if bundles.isEmpty { return }
        for bundleID in bundles {
            results.append(contentsOf: browserWindows(bundleID: bundleID).map { scanWindow($0) })
        }

        let zoomDesktop = scanZoomDesktop()
        let teamsDesktop = scanTeamsDesktop()
        let googleTabs = results.reduce(0) { $0 + $1.googleMeetTabCount }
        let zoomTabs = results.reduce(0) { $0 + $1.zoomNamedTabCount }
        let teamsTabs = results.reduce(0) { $0 + $1.teamsNamedTabCount }
        let microphoneTabSignatures = results.reduce(into: Set<String>()) {
            $0.formUnion($1.microphoneRecordingTabSignatures)
        }
        let microphoneTabs = microphoneTabSignatures.count
        let meetingWindows = results.filter(\.hasMeeting).count
        let googleStates = results.reduce(into: Set<Bool>()) {
            $0.formUnion($1.googleMuteStates)
        }
        let zoomStates = results.reduce(into: Set<Bool>()) {
            $0.formUnion($1.zoomMuteStates)
        }
        let teamsStates = results.reduce(into: Set<Bool>()) {
            $0.formUnion($1.teamsMuteStates)
        }

        // Multiple live meetings/tabs are intentionally unsupported. An
        // invisible automatic feature must never guess which meeting to follow.
        let matchingZoomWebTab =
            zoomTabSignature.map(microphoneTabSignatures.contains) ?? false
        let normalizedTeamsSignatures = Set(
            microphoneTabSignatures.map(normalizedTeamsTabSignature)
        )
        let matchingTeamsWebTab =
            teamsTabSignature.map(normalizedTeamsSignatures.contains) ?? false
        let googlePresent = googleTabs > 0 || !googleStates.isEmpty
        let zoomWebPresent =
            zoomTabs > 0
            || !zoomStates.isEmpty
            || (activeProvider == .zoomWeb && matchingZoomWebTab)
        let teamsWebPresent =
            teamsTabs > 0
            || !teamsStates.isEmpty
            || (activeProvider == .teamsWeb && matchingTeamsWebTab)
        let zoomDesktopPresent = zoomDesktop.isPresent
        let teamsDesktopPresent = teamsDesktop.isPresent

        // The Teams or Zoom app is in a call and its own Mic button is clear.
        // A leftover Meet or Zoom tab must not keep the microphone open.
        if teamsDesktop.muteStates.count == 1, let muted = teamsDesktop.muteStates.first {
            updateKnownState(.teamsDesktop, muted: muted)
            return
        }
        if zoomDesktop.meetingHostCount <= 1,
           zoomDesktop.muteStates.count == 1,
           let muted = zoomDesktop.muteStates.first {
            updateKnownState(.zoomDesktop, muted: muted)
            return
        }

        let providerCount = [
            googlePresent,
            zoomWebPresent,
            teamsWebPresent,
            zoomDesktopPresent,
            teamsDesktopPresent
        ].filter { $0 }.count
        guard googleTabs <= 1,
              zoomTabs <= 1,
              teamsTabs <= 1,
              microphoneTabs <= 1,
              meetingWindows <= 1,
              googleStates.count <= 1,
              zoomStates.count <= 1,
              teamsStates.count <= 1,
              zoomDesktop.meetingHostCount <= 1,
              zoomDesktop.muteStates.count <= 1,
              teamsDesktop.meetingWindowCount <= 1,
              teamsDesktop.muteStates.count <= 1,
              providerCount <= 1 else {
            markAmbiguous()
            return
        }

        let meetBrowser = (front == "com.google.Chrome" || front == "com.apple.Safari") ? front : nil
        if let muted = googleStates.first {
            updateKnownState(.googleMeet, muted: muted, meetBrowser: meetBrowser)
        } else if let muted = zoomStates.first {
            updateKnownState(
                .zoomWeb,
                muted: muted,
                browserSignature: microphoneTabs == 1
                    ? microphoneTabSignatures.first
                    : nil
            )
        } else if let muted = teamsStates.first {
            updateKnownState(
                .teamsWeb,
                muted: muted,
                browserSignature: microphoneTabs == 1
                    ? microphoneTabSignatures.first
                    : nil
            )
        } else if let muted = zoomDesktop.muteStates.first {
            updateKnownState(.zoomDesktop, muted: muted)
        } else if let muted = teamsDesktop.muteStates.first {
            updateKnownState(.teamsDesktop, muted: muted)
        } else if activeProvider == .googleMeet,
                  googleTabs == 1,
                  googlePresent {
            // Web controls disappear when another tab is selected. Keep the
            // last state only while Chrome still exposes the live meeting tab.
            meetingPresent = true
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "google-background"
            )
        } else if activeProvider == .zoomWeb,
                  zoomWebPresent,
                  matchingZoomWebTab {
            meetingPresent = true
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "zoom-background"
            )
        } else if activeProvider == .teamsWeb,
                  teamsWebPresent,
                  matchingTeamsWebTab {
            meetingPresent = true
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "teams-background"
            )
        } else if activeProvider == .zoomDesktop,
                  zoomDesktopPresent {
            // Zoom removes its mute control when the toolbar hides. CptHost
            // remains alive for the call and disappears when the call ends.
            meetingPresent = true
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "zoom-desktop-background"
            )
        } else if activeProvider == .teamsDesktop,
                  teamsDesktopPresent {
            // Teams can temporarily hide its meeting controls while the call
            // window remains present. Preserve the last definitive state.
            meetingPresent = true
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "teams-desktop-background"
            )
        } else if googlePresent, googleStates.isEmpty {
            // The Meet tab is there, but the mic button was not readable.
            // A mute we already saw stays muted. The call audio is separate.
            meetingPresent = true
            activeProvider = .googleMeet
            if let meetBrowser { lockedMeetBrowser = meetBrowser }
            applyDecision(
                lastKnownMuted == true ? .suppress : .allow,
                state: "google-unseen-mute"
            )
        } else if googlePresent
                    || zoomWebPresent
                    || teamsWebPresent
                    || zoomDesktopPresent
                    || teamsDesktopPresent {
            markUnknown()
        } else if keepMuteWhileMeetingTabRemains() {
            return
        } else {
            clearMeeting()
        }

    }

    /// Thread is in front. Keep the call already chosen, and do not look at a
    /// second app. A background tab still cannot start mute follow.
    private func keepLockedMeetingWhileThreadIsFront() {
        guard let activeProvider else { return }
        switch activeProvider {
        case .googleMeet:
            guard let browser = lockedMeetBrowser else { return }
            if browser == "org.mozilla.firefox" { return }
            guard browser == "com.google.Chrome" || browser == "com.apple.Safari" else { return }
            let results = browserWindows(bundleID: browser).map { scanWindow($0) }
            let googleTabs = results.reduce(0) { $0 + $1.googleMeetTabCount }
            let googleStates = results.reduce(into: Set<Bool>()) {
                $0.formUnion($1.googleMuteStates)
            }
            if googleTabs > 1 || googleStates.count > 1 {
                markAmbiguous()
                return
            }
            if let muted = googleStates.first {
                updateKnownState(.googleMeet, muted: muted, meetBrowser: browser)
            } else if googleTabs == 1 {
                meetingPresent = true
                applyDecision(
                    lastKnownMuted == true ? .suppress : .allow,
                    state: "google-background"
                )
            } else if !keepMuteWhileMeetingTabRemains() {
                clearMeeting()
            }
        case .zoomDesktop:
            let zoom = scanZoomDesktop()
            if zoom.meetingHostCount <= 1,
               zoom.muteStates.count == 1,
               let muted = zoom.muteStates.first {
                updateKnownState(.zoomDesktop, muted: muted)
            } else if zoom.isPresent {
                meetingPresent = true
                applyDecision(
                    lastKnownMuted == true ? .suppress : .allow,
                    state: "zoom-desktop-background"
                )
            } else {
                clearMeeting()
            }
        case .teamsDesktop:
            let teams = scanTeamsDesktop()
            if teams.meetingWindowCount <= 1,
               teams.muteStates.count == 1,
               let muted = teams.muteStates.first {
                updateKnownState(.teamsDesktop, muted: muted)
            } else if teams.isPresent {
                meetingPresent = true
                applyDecision(
                    lastKnownMuted == true ? .suppress : .allow,
                    state: "teams-desktop-background"
                )
            } else {
                clearMeeting()
            }
        case .zoomWeb, .teamsWeb:
            return
        }
    }

    private static func isThreadApp(_ bundleID: String?) -> Bool {
        bundleID == "com.thread.app" || bundleID == "com.thread.app.dev"
    }

    private func updateKnownState(
        _ provider: Provider,
        muted: Bool,
        browserSignature: String? = nil,
        meetBrowser: String? = nil
    ) {
        activeProvider = provider
        if provider == .googleMeet {
            if let meetBrowser { lockedMeetBrowser = meetBrowser }
        } else {
            lockedMeetBrowser = nil
        }
        zoomTabSignature =
            provider == .zoomWeb ? browserSignature : nil
        teamsTabSignature =
            provider == .teamsWeb
                ? browserSignature.map(normalizedTeamsTabSignature)
                : nil
        meetingPresent = true
        lastKnownMuted = muted
        let prefix: String
        switch provider {
        case .googleMeet:
            prefix = "google"
        case .zoomWeb:
            prefix = "zoom-web"
        case .teamsWeb:
            prefix = "teams-web"
        case .zoomDesktop:
            prefix = "zoom-desktop"
        case .teamsDesktop:
            prefix = "teams-desktop"
        }
        applyDecision(
            muted ? .suppress : .allow,
            state: "\(prefix)-\(muted ? "muted" : "unmuted")"
        )
    }

    private func markAmbiguous() {
        meetingPresent = true
        activeProvider = nil
        lockedMeetBrowser = nil
        zoomTabSignature = nil
        teamsTabSignature = nil
        lastKnownMuted = nil
        applyDecision(.allow, state: "ambiguous")
    }

    private func markUnknown() {
        meetingPresent = true
        activeProvider = nil
        lockedMeetBrowser = nil
        zoomTabSignature = nil
        teamsTabSignature = nil
        lastKnownMuted = nil
        applyDecision(.hold, state: "unknown")
    }

    private func scanWindow(_ root: AXUIElement, maximumNodes: Int = 2_500) -> WindowResult {
        var result = WindowResult()
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var seen: [CFHashCode: [AXUIElement]] = [:]

        while index < queue.count, index < maximumNodes {
            let (element, depth) = queue[index]
            index += 1

            let identity = CFHash(element)
            if seen[identity, default: []].contains(where: { CFEqual($0, element) }) {
                continue
            }
            seen[identity, default: []].append(element)

            let role = stringAttribute(element, kAXRoleAttribute as String)
            let description = stringAttribute(
                element,
                kAXDescriptionAttribute as String
            )
            let title = stringAttribute(element, kAXTitleAttribute as String)

            if role == "AXButton" || role == "AXToggleButton" || role == "AXCheckBox" {
                // Description, then title. Help text can mention both actions and
                // would mark an open microphone as muted.
                if let muted = googleMuted(element, description: description, title: title) {
                    result.googleMuteStates.insert(muted)
                }
                let blob = controlBlob(element, description: description, title: title)
                if blob.contains("unmute my microphone") || blob == "join audio" {
                    result.zoomMuteStates.insert(true)
                } else if blob.contains("mute my microphone") {
                    result.zoomMuteStates.insert(false)
                }

                // Teams' self-mute control exposes the action that clicking it
                // would perform. "Unmute" is definitive; "Mute" is used only
                // when no Unmute control exists because participant controls
                // can also expose Mute actions.
                if isTeamsSelfMuteAction(
                    blob,
                    action: "unmute"
                ) {
                    result.foundTeamsUnmuteControl = true
                } else if isTeamsSelfMuteAction(
                    blob,
                    action: "mute"
                ) {
                    result.foundTeamsMuteControl = true
                }
            }

            if role == "AXRadioButton" {
                let tabText = [title, description]
                    .compactMap { $0 }
                    .joined(separator: " ")
                    .lowercased()
                if tabText.contains("microphone recording") {
                    result.microphoneRecordingTabSignatures.insert(
                        microphoneTabSignature(tabText)
                    )
                }
                if (tabText.contains("meet -")
                    || tabText.contains("meet.google.com"))
                    && tabText.contains("microphone recording") {
                    result.googleMeetTabCount += 1
                }
                if (tabText.contains("zoom") || tabText.contains("zoom.us"))
                    && tabText.contains("microphone recording") {
                    result.zoomNamedTabCount += 1
                }
                if (tabText.contains("microsoft teams")
                    || tabText.contains("teams.microsoft")
                    || tabText.contains("teams.live"))
                    && tabText.contains("microphone recording") {
                    result.teamsNamedTabCount += 1
                }
            }

            // Breadth-first traversal sees Chrome's shallow tab strip before
            // deeper web controls. Once both signals are found, the remaining
            // meeting DOM cannot change this window's answer.
            let foundGoogle =
                result.googleMeetTabCount == 1
                && result.googleMuteStates.count == 1
            let foundZoom =
                result.microphoneRecordingTabSignatures.count == 1
                && result.zoomMuteStates.count == 1
            let foundTeams =
                result.teamsNamedTabCount == 1
                && (
                    result.foundTeamsUnmuteControl
                        || result.foundTeamsMuteControl
                )
            if foundGoogle
                || foundZoom
                || foundTeams
                || result.googleMeetTabCount > 1
                || result.zoomNamedTabCount > 1
                || result.microphoneRecordingTabSignatures.count > 1
                || result.googleMuteStates.count > 1
                || result.zoomMuteStates.count > 1 {
                break
            }

            guard depth < 28 else { continue }
            for child in elementArrayAttribute(
                element,
                kAXChildrenAttribute as String
            ) {
                queue.append((child, depth + 1))
            }
        }

        if result.teamsNamedTabCount == 1 {
            if result.foundTeamsUnmuteControl {
                result.teamsMuteStates.insert(true)
            } else if result.foundTeamsMuteControl {
                result.teamsMuteStates.insert(false)
            }
        }
        return result
    }

    /// The Teams toolbar button is labeled Mic. The action, mute or unmute, is
    /// often on the description, the title, or the help text rather than the word Mic.
    private func teamsControlText(_ element: AXUIElement) -> String {
        var parts: [String] = []
        for attribute in [
            kAXDescriptionAttribute as String,
            kAXTitleAttribute as String,
            kAXValueAttribute as String,
            "AXHelp"
        ] {
            if let text = stringAttribute(element, attribute) {
                parts.append(text)
            }
        }
        for child in elementArrayAttribute(element, kAXChildrenAttribute as String) {
            for attribute in [
                kAXDescriptionAttribute as String,
                kAXTitleAttribute as String,
                kAXValueAttribute as String
            ] {
                if let text = stringAttribute(child, attribute) {
                    parts.append(text)
                }
            }
        }
        return parts
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    /// The button offers to unmute, so the microphone is currently muted.
    private func teamsMicIsMuted(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        if text.contains("unmute") { return true }
        return text.contains("mic is off")
            || text.contains("microphone is off")
            || text.contains("turn on mic")
            || text.contains("turn mic on")
    }

    /// The button offers to mute, so the microphone is currently open.
    private func teamsMicIsOpen(_ text: String) -> Bool {
        guard !text.isEmpty, !teamsMicIsMuted(text) else { return false }
        if text.contains("mute") { return true }
        return text.contains("mic is on")
            || text.contains("microphone is on")
            || text.contains("turn off mic")
            || text.contains("turn mic off")
    }

    private func isTeamsSelfMuteAction(
        _ description: String?,
        action: String
    ) -> Bool {
        guard let description else { return false }
        if description == action { return true }
        return [
            "\(action) (",
            "\(action) microphone",
            "\(action) your microphone",
            "\(action) mic"
        ].contains(where: description.hasPrefix)
    }

    private func normalizedTeamsTabSignature(_ signature: String) -> String {
        let trimmed = signature.trimmingCharacters(
            in: .whitespacesAndNewlines
        )
        guard trimmed.first == "(",
              let close = trimmed.firstIndex(of: ")") else {
            return trimmed
        }
        let countStart = trimmed.index(after: trimmed.startIndex)
        let count = trimmed[countStart..<close]
        guard !count.isEmpty, count.allSatisfy(\.isNumber) else {
            return trimmed
        }
        return trimmed[trimmed.index(after: close)...]
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func microphoneTabSignature(_ tabText: String) -> String {
        guard let marker = tabText.range(of: "microphone recording") else {
            return tabText
        }
        return tabText[..<marker.lowerBound]
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—"))
    }

    private func scanTeamsDesktop() -> TeamsDesktopResult {
        var result = TeamsDesktopResult()
        let apps = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.microsoft.teams2"
        )
        for runningApp in apps {
            let app = AXUIElementCreateApplication(
                runningApp.processIdentifier
            )
            AXUIElementSetAttributeValue(
                app,
                "AXManualAccessibility" as CFString,
                kCFBooleanTrue
            )
            let windows = elementArrayAttribute(
                app,
                kAXWindowsAttribute as String
            )
            for window in windows {
                let windowResult = scanTeamsDesktopWindow(in: window)
                if windowResult.isMeetingWindow {
                    // A Teams call can expose the same call controls in more
                    // than one auxiliary window. Treat that as one provider,
                    // not multiple simultaneous meetings.
                    result.meetingWindowCount = 1
                }
                result.muteStates.formUnion(windowResult.muteStates)
            }
        }
        return result
    }

    private func scanTeamsDesktopWindow(
        in root: AXUIElement
    ) -> (isMeetingWindow: Bool, muteStates: Set<Bool>) {
        let maximumNodes = 3_000
        var foundLeaveControl = false
        var foundMuteControl = false
        var foundUnmuteControl = false
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var seen: [CFHashCode: [AXUIElement]] = [:]

        while index < queue.count, index < maximumNodes {
            let (element, depth) = queue[index]
            index += 1
            let identity = CFHash(element)
            if seen[identity, default: []].contains(where: {
                CFEqual($0, element)
            }) {
                continue
            }
            seen[identity, default: []].append(element)

            if stringAttribute(
                element,
                kAXRoleAttribute as String
            ) == "AXButton" {
                let description = teamsControlText(element)
                if teamsMicIsMuted(description) {
                    foundUnmuteControl = true
                } else if teamsMicIsOpen(description) {
                    foundMuteControl = true
                }
                if description == "leave"
                    || description.hasPrefix("leave")
                    || description.contains(" hang up")
                    || description == "hang up"
                    || description == "end call"
                    || description.hasPrefix("end call") {
                    foundLeaveControl = true
                }
            }

            if foundUnmuteControl || foundMuteControl {
                break
            }
            guard depth < 28 else { continue }
            for child in elementArrayAttribute(
                element,
                kAXChildrenAttribute as String
            ) {
                queue.append((child, depth + 1))
            }
        }
        var states: Set<Bool> = []
        if foundUnmuteControl {
            states.insert(true)
        } else if foundMuteControl {
            states.insert(false)
        }
        let isMeetingWindow = foundLeaveControl || !states.isEmpty
        return (isMeetingWindow, states)
    }

    private func scanZoomDesktop() -> ZoomDesktopResult {
        var result = ZoomDesktopResult()
        let apps = NSWorkspace.shared.runningApplications
        result.meetingHostCount = apps.filter {
            $0.bundleIdentifier == "us.zoom.CptHost"
        }.count

        for app in apps where app.bundleIdentifier == "us.zoom.xos" {
            let root = AXUIElementCreateApplication(app.processIdentifier)
            var windows = elementArrayAttribute(
                root,
                kAXWindowsAttribute as String
            )
            if windows.isEmpty,
               let focused = elementAttribute(
                   root,
                   kAXFocusedWindowAttribute as String
               ) {
                windows = [focused]
            }
            for window in windows {
                result.muteStates.formUnion(
                    scanZoomDesktopWindow(window)
                )
            }
        }
        return result
    }

    private func scanZoomDesktopWindow(
        _ root: AXUIElement
    ) -> Set<Bool> {
        var states: Set<Bool> = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        var seen: [CFHashCode: [AXUIElement]] = [:]

        while index < queue.count, index < 2_500 {
            let (element, depth) = queue[index]
            index += 1
            let identity = CFHash(element)
            if seen[identity, default: []].contains(
                where: { CFEqual($0, element) }
            ) {
                continue
            }
            seen[identity, default: []].append(element)

            if stringAttribute(
                element,
                kAXRoleAttribute as String
            ) == "AXButton" {
                switch stringAttribute(
                    element,
                    kAXDescriptionAttribute as String
                )?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .lowercased() {
                case "unmute my audio":
                    states.insert(true)
                case "mute my audio":
                    states.insert(false)
                default:
                    break
                }
            }

            if states.count > 1 {
                break
            }

            guard depth < 28 else { continue }
            for child in elementArrayAttribute(
                element,
                kAXChildrenAttribute as String
            ) {
                queue.append((child, depth + 1))
            }
        }
        return states
    }

    /// The mute button left the visible page, but the meeting tab is still open.
    /// Keep the last muted or unmuted answer instead of turning the mic back on.
    private func keepMuteWhileMeetingTabRemains() -> Bool {
        guard recordingActive, let activeProvider, let lastKnownMuted else { return false }
        let snippets: [String]
        switch activeProvider {
        case .googleMeet:
            snippets = ["meet.google.com"]
        case .teamsWeb:
            snippets = ["teams.microsoft", "teams.live"]
        case .zoomWeb:
            snippets = ["zoom.us/"]
        default:
            return false
        }
        switch MeetingDetector.chromeTabState(matching: snippets) {
        case .present, .unknown:
            meetingPresent = true
            applyDecision(lastKnownMuted ? .suppress : .allow, state: "tab-still-open")
            return true
        case .absent:
            return false
        }
    }

    private func clearMeeting() {
        meetingPresent = false
        activeProvider = nil
        lockedMeetBrowser = nil
        zoomTabSignature = nil
        teamsTabSignature = nil
        lastKnownMuted = nil
        applyDecision(.allow, state: "none")
    }

    private func applyDecision(
        _ decision: MicrophoneTranscriptionGate.Decision,
        state: String? = nil
    ) {
        let changed = decision != currentDecision
        if changed {
            currentDecision = decision
            holdTimedOut = false
            holdGeneration += 1
        }

        if recordingActive {
            switch decision {
            case .allow, .suppress:
                gate.setDecision(decision)
            case .hold:
                gate.setDecision(holdTimedOut ? .allow : .hold)
                if changed {
                    scheduleHoldTimeout()
                }
            }
        }

        #if DEBUG
        if changed, let state {
            logger.info(
                "STATE value=\(state, privacy: .public) decision=\(String(describing: decision), privacy: .public)"
            )
        }
        #endif
    }

    private func scheduleHoldTimeout() {
        holdGeneration += 1
        let generation = holdGeneration
        queue.asyncAfter(deadline: .now() + .seconds(1)) { [weak self] in
            guard let self,
                  recordingActive,
                  currentDecision == .hold,
                  generation == holdGeneration else { return }
            holdTimedOut = true
            gate.setDecision(.allow)
        }
    }

    private func elementAttribute(
        _ element: AXUIElement,
        _ attribute: String
    ) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute as CFString,
            &value
        ) == .success,
              let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return value as! AXUIElement
    }

    private func elementArrayAttribute(
        _ element: AXUIElement,
        _ attribute: String
    ) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute as CFString,
            &value
        ) == .success,
              let array = value as? [AXUIElement] else { return [] }
        return array
    }

    private func stringAttribute(
        _ element: AXUIElement,
        _ attribute: String
    ) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            attribute as CFString,
            &value
        ) == .success,
              let value else { return nil }
        if let string = value as? String { return string }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }
}

/// The mute read's latest look at the Meet button. Fresh for the same 2.5s
/// the mute decision trusts. A failed read does not change it.
enum MeetPageButton {
    enum State { case present, missing }
    private static let lock = NSLock()
    private static var state: State?
    private static var at = Date.distantPast

    static func note(_ state: State) {
        lock.lock()
        self.state = state
        at = Date()
        lock.unlock()
    }

    static func latest() -> State? {
        lock.lock()
        defer { lock.unlock() }
        guard let state, Date().timeIntervalSince(at) < 2.5 else { return nil }
        return state
    }
}

/// Asks the Meet tab whether its own microphone button is muted.
/// Chrome runs the script only when Allow JavaScript from Apple Events is on.
private final class ChromeMeetMuteScript: @unchecked Sendable {
    enum Answer {
        case muted
        case open
        case missing
        case failed
    }

    static let shared = ChromeMeetMuteScript()

    /// One lookup on the mic button. No walk of the page.
    /// A hidden leftover control does not count. Only a button on screen is the live mic.
    private static let javaScript =
        "(function(){function vis(el){if(!el||el.getAttribute('aria-hidden')==='true')return false;" +
        "var r=el.getClientRects();return !!(r&&r.length&&r[0].width>0&&r[0].height>0);}" +
        "var list=document.querySelectorAll('[data-is-muted]');" +
        "for(var i=0;i<list.length;i++){var b=list[i];if(!vis(b))continue;" +
        "var blob=(b.getAttribute('aria-label')||'')+'\\n'+(b.innerText||'');" +
        "if(/\\bmic_off\\b/.test(blob)||/(^|\\n)mic(\\n|$)/.test(blob)||/microphone/i.test(blob)){" +
        "return b.getAttribute('data-is-muted')==='true'?'muted':'open';}}" +
        "return 'missing';})()"

    private var script: NSAppleScript?

    static func read(completion: @escaping @Sendable (Answer) -> Void) {
        shared.readOnMain(completion: completion)
    }

    private func readOnMain(completion: @escaping @Sendable (Answer) -> Void) {
        let run = { [self] in
            if script == nil {
                script = NSAppleScript(source: """
                tell application "Google Chrome"
                    if (count of windows) is 0 then return "missing"
                    set t to active tab of front window
                    try
                        set u to URL of t
                    on error
                        return "missing"
                    end try
                    if u does not contain "meet.google.com/" then return "missing"
                    try
                        return execute t javascript "\(Self.javaScript)"
                    on error
                        return "failed"
                    end try
                end tell
                """)
            }
            var errorInfo: NSDictionary?
            let result = script?.executeAndReturnError(&errorInfo)
            if errorInfo != nil {
                completion(.failed)
                return
            }
            let tokens = (result?.stringValue ?? "")
                .split(separator: "\n")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { $0 == "muted" || $0 == "open" }
            if tokens.isEmpty {
                completion(.missing)
                return
            }
            if tokens.contains("muted"), tokens.contains("open") {
                completion(.failed)
                return
            }
            completion(tokens[0] == "muted" ? .muted : .open)
        }
        if Thread.isMainThread {
            run()
        } else {
            DispatchQueue.main.async(execute: run)
        }
    }
}
