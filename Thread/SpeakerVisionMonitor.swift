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
import CoreGraphics
import Foundation
import OSLog
import ScreenCaptureKit

/// How a speaking-marker rectangle is resolved to a participant name.
enum SpeakerMatch {
    /// The name label nearest the marker's bottom-left corner.
    case nearestCorner
    /// A name label lying inside the marker, closest to its bottom-left corner
    /// if several do.
    case containment
}

/// A supported browser meeting app and how to recognize it in the accessibility
/// tree. For Meet and Teams the active speaker is marked by a DOM class the web
/// app toggles on that participant's tile; Zoom instead has one permanent
/// active-speaker frame. Both were found by running the Debug "Watch" probe
/// during a call.
enum MeetingApp: CaseIterable {
    case googleMeet
    case microsoftTeams
    case zoom

    /// URL substrings that identify the meeting's web area.
    var urlSubstrings: [String] {
        switch self {
        case .googleMeet: return ["meet.google.com"]
        case .microsoftTeams:
            return ["teams.microsoft.com", "teams.live.com", "teams.cloud.microsoft"]
        case .zoom: return ["zoom.us", "zoom.com"]
        }
    }

    /// Fallback hints matched against the web area's title when the URL is empty
    /// — which is the common case, not the exception. They have to be specific
    /// enough not to poach each other: a bare "meet" also matches a Teams window
    /// titled "Meeting with …", and since Meet is tried first it would claim the
    /// call and then find none of its own markers.
    var titleHints: [String] {
        switch self {
        case .googleMeet: return ["meet.google.com", "meet -", "google meet"]
        case .microsoftTeams: return ["microsoft teams", "teams -"]
        case .zoom: return ["zoom meeting", "zoom workplace", "my meeting"]
        }
    }

    /// DOM class tokens found just below the web area, for providers neither the
    /// URL nor the title can identify. Zoom titles the tab after the meeting
    /// topic ("New"), so the only dependable signal is its own markup.
    var domSignatures: [String] {
        switch self {
        case .googleMeet, .microsoftTeams: return []
        case .zoom: return ["pwa-webclient", "pwa-webclient__iframe"]
        }
    }

    /// Native apps that host only this provider's meetings. Inside one of these
    /// any web area is ours, whatever the window is titled — the desktop shell
    /// exposes no URL and titles the window after the meeting, not the product.
    var nativeBundleIDs: Set<String> {
        switch self {
        case .googleMeet: return []
        case .microsoftTeams: return ["com.microsoft.teams2"]
        case .zoom: return ["us.zoom.xos"]
        }
    }

    /// DOM class tokens the app toggles on the active speaker's tile. Empty means
    /// "not yet discovered" — such a provider is skipped by live detection until
    /// its marker is filled in from a Debug "Watch" probe run.
    var speakingClasses: Set<String> {
        switch self {
        case .googleMeet: return ["kssMZb"]
        case .microsoftTeams:
            // The griffel style atoms Teams swaps onto the active speaker's tile
            // (discovered via the Debug "Watch" probe). Runtime `___`-prefixed
            // tokens are excluded — they change per session. `vdi-frame-occlusion`
            // is included but may also track video rendering; the border atoms are
            // the primary signal.
            return ["frwhdur", "f578s74", "f4mjgsl", "f1xul6tz", "fj20gam",
                    "f3ve9t9", "vdi-frame-occlusion"]
        case .zoom:
            // Chrome Zoom marks the person it is highlighting. Speaker view
            // uses the large frame. Gallery uses the active thumbnail, or a
            // small speaking icon on that tile. The name is on the same tile.
            return ["speaker-active-container__video-frame",
                    "speaker-active-container__wrap",
                    "speaker-bar-container__video-frame--active",
                    "participants-icon__voip-speaking-icon",
                    "audio-voip-active-icon"]
        }
    }

    /// How a marker rectangle is tied to a name label. Meet and Teams put the
    /// marker on (or around) the tile and the name at its bottom-left corner.
    /// Zoom's marker is the whole active frame, so the name it holds is the one
    /// inside it — and its controls overlay the video, which makes proximity
    /// alone pick up "End" and "Participants".
    var speakerMatch: SpeakerMatch {
        switch self {
        case .googleMeet, .microsoftTeams: return .nearestCorner
        case .zoom: return .containment
        }
    }

    /// Whether a name detected while *you* were talking is your own. On Meet it
    /// is: your tile glows with your name in your own client. On Teams your tile
    /// carries no name label, and on Zoom the active frame holds whoever else is
    /// in the call — so voting there learns a remote participant as your name,
    /// which then also suppresses their real label on meeting lines.
    var timelineNamesLocalUser: Bool {
        switch self {
        case .googleMeet: return true
        case .microsoftTeams, .zoom: return false
        }
    }

    /// A class one of the label's ancestors must carry for it to count as a
    /// participant name, for providers whose chrome sits inside the marker.
    var labelAncestorClass: String? {
        switch self {
        case .googleMeet, .microsoftTeams: return nil
        case .zoom: return "video-avatar"
        }
    }

    var label: String {
        switch self {
        case .googleMeet: return "Google Meet"
        case .microsoftTeams: return "Microsoft Teams"
        case .zoom: return "Zoom"
        }
    }
}

/// Apps that can host a meeting's web content, in the order we try them. Nothing
/// in the search is browser-specific — we walk each app's windows for a web area
/// matching a provider — so a native shell that renders the same web frontend
/// (Teams desktop) belongs here too, and only shows up if it exposes DOM classes.
let meetingHostBundleIDs = [
    "com.google.Chrome",
    "com.google.Chrome.beta",
    "com.google.Chrome.canary",
    "com.microsoft.edgemac",
    "com.brave.Browser",
    "company.thebrowser.Browser", // Arc
    "org.chromium.Chromium",
    "com.microsoft.teams2", // Teams desktop, whose window has no AXURL
    "us.zoom.xos", // Zoom desktop; unknown whether it exposes a web area at all
]

/// One observation of who was on screen as the active speaker at a moment.
struct ActiveSpeakerSample {
    let time: Date
    let name: String
    let confidence: Double
}

/// A thread-safe, time-indexed history of active-speaker observations. The
/// transcript never waits on this; it queries "who was speaking during this
/// line?" after the fact and tolerates a nil answer.
final class SpeakerTimeline: @unchecked Sendable {
    private let lock = NSLock()
    private var samples: [ActiveSpeakerSample] = []
    private let maxAge: TimeInterval = 600

    /// Fired (on an arbitrary queue) whenever a new sample lands, so the owner
    /// can trigger an async backfill of recently committed lines.
    var onSample: (@Sendable () -> Void)?

    func add(_ sample: ActiveSpeakerSample) {
        lock.lock()
        samples.append(sample)
        let cutoff = Date().addingTimeInterval(-maxAge)
        if samples.first.map({ $0.time < cutoff }) == true {
            samples.removeAll { $0.time < cutoff }
        }
        lock.unlock()
        onSample?()
    }

    func reset() {
        lock.lock(); samples.removeAll(); lock.unlock()
    }

    /// The dominant speaker during `[start, end]`. `pad` extends the window past
    /// `end` (the marker lags the audio slightly); `minShare` is the fraction of
    /// weighted observations the winner must hold; `minSamples` is how many
    /// observations must exist at all. Returns nil unless one name clearly wins.
    ///
    /// The defaults are eager (for the live on-screen guess). Persisted labels
    /// call this with a stricter share, more required samples, and a smaller pad
    /// so a fading neighbor at a turn boundary can't get written to disk.
    func dominantName(from start: Date, to end: Date,
                      pad: TimeInterval = 0.6,
                      minShare: Double = 0.5,
                      minSamples: Int = 1) -> String? {
        let paddedEnd = end.addingTimeInterval(pad)
        lock.lock()
        let window = samples.filter { $0.time >= start && $0.time <= paddedEnd }
        lock.unlock()
        guard window.count >= minSamples else { return nil }

        var weight: [String: Double] = [:]
        var counts: [String: Int] = [:]
        for sample in window {
            weight[sample.name, default: 0] += sample.confidence
            counts[sample.name, default: 0] += 1
        }
        guard let top = weight.max(by: { $0.value < $1.value }) else { return nil }
        let total = weight.values.reduce(0, +)
        guard total > 0, top.value / total >= minShare else { return nil }
        // The winner needs real support, not one stray frame, when strict.
        guard (counts[top.key] ?? 0) >= min(minSamples, 2) else { return nil }
        return top.key
    }

    /// The most recent active speaker within `window` seconds of now.
    func currentName(window: TimeInterval = 2.5) -> String? {
        let now = Date()
        return dominantName(from: now.addingTimeInterval(-window), to: now)
    }

    /// The distinct set of participants observed speaking in `[start, end]`.
    /// Used by carry-forward: an empty set (or a set holding only the previous
    /// speaker) means no *other* participant spoke during an unlabeled turn.
    func namesInWindow(from start: Date, to end: Date, pad: TimeInterval = 0.4) -> Set<String> {
        let paddedEnd = end.addingTimeInterval(pad)
        lock.lock()
        let names = Set(samples.filter { $0.time >= start && $0.time <= paddedEnd }.map(\.name))
        lock.unlock()
        return names
    }
}

/// Figures out who is talking in a browser meeting (Google Meet, Microsoft
/// Teams) entirely on device, by reading the browser's accessibility tree — no
/// pixels, no models, no network.
///
/// The web app marks the speaking participant's tile in the DOM with a class
/// (Meet's `kssMZb`, discovered by diffing the tree during speech; see
/// `MeetingApp`). We find every element carrying that class, read its on-screen
/// rectangle, and match it to the participant whose name label sits at that
/// tile's bottom-left corner. This is invariant to tile color, camera on/off,
/// and gallery vs spotlight layout — all the cases the earlier pixel-glow
/// approach couldn't handle.
///
/// It runs on its own utility queue and only ever *writes* observations into a
/// `SpeakerTimeline`; it is never on the transcript's critical path.
final class SpeakerVisionMonitor: @unchecked Sendable {
    static let shared = SpeakerVisionMonitor()

    let timeline = SpeakerTimeline()

    /// Your own display name, when the meeting app labels your tile with it
    /// (Teams does; Meet doesn't). Authoritative: no voting needed.
    var localName: String? {
        localNameLock.withLock { detectedLocalName }
    }

    /// The provider whose call we last found, so callers can tell what the
    /// timeline's names do and don't mean on this surface.
    var provider: MeetingApp? {
        localNameLock.withLock { detectedProvider }
    }

    private let localNameLock = NSLock()
    private var detectedLocalName: String?
    private var detectedProvider: MeetingApp?

    private let queue = DispatchQueue(label: "com.thread.speaker-vision", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var running = false

    /// Max distance (px) from a marker's bottom-left corner to its name label to
    /// accept the match; rejects cross-tile matches when a name is pruned.
    private let maxCornerDistance: CGFloat = 300

    #if DEBUG
    private let logger = Logger(subsystem: "com.thread.app.dev", category: "SpeakerVision")
    #endif

    // MARK: - Lifecycle

    func start() {
        queue.async { [weak self] in self?.startOnQueue() }
    }

    /// Reschedules the look timer if a recording is already running. Names
    /// already collected stay. The next Start picks the rate up on its own.
    func applyRate() {
        queue.async { [weak self] in
            guard let self, self.running else { return }
            self.timer?.cancel()
            self.timer = nil
            self.startOnQueue()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            timer?.cancel()
            timer = nil
            running = false
            timeline.reset()
            localNameLock.withLock {
                self.detectedLocalName = nil
                self.detectedProvider = nil
            }
        }
    }

    /// One-shot manual scan (Debug menu), independent of recording.
    func analyzeOnce() {
        queue.async { [weak self] in self?.scan(manual: true) }
    }

    private func startOnQueue() {
        guard timer == nil else { return }
        running = true
        let intervalMS = SpeakerIdentificationRate.current.intervalMS
        let leewayMS = max(20, intervalMS / 5)
        let source = DispatchSource.makeTimerSource(queue: queue)
        source.schedule(deadline: .now() + .milliseconds(intervalMS),
                        repeating: .milliseconds(intervalMS),
                        leeway: .milliseconds(leewayMS))
        source.setEventHandler { [weak self] in self?.scan(manual: false) }
        timer = source
        source.resume()
    }

    // MARK: - Scan

    private func scan(manual: Bool) {
        guard running || manual else { return }
        guard AXIsProcessTrusted() else {
            #if DEBUG
            if manual { logger.info("SV(ax): accessibility permission not granted") }
            #endif
            return
        }

        // The Zoom app knows its own tiles. Prefer it over a browser tab, which
        // can be a leftover Zoom page and would hide the desktop meeting.
        if let speaker = zoomDesktopSpeaker() {
            localNameLock.withLock {
                detectedProvider = .zoom
                if detectedLocalName == nil { detectedLocalName = NSFullUserName() }
            }
            timeline.add(ActiveSpeakerSample(time: Date(), name: speaker.name,
                                             confidence: speaker.confidence))
            #if DEBUG
            logger.info("SV(ax): [Zoom desktop] \(speaker.name, privacy: .public)")
            #endif
            return
        }

        // Only providers whose speaking marker we've discovered can be detected.
        let providers = MeetingApp.allCases.filter { !$0.speakingClasses.isEmpty }

        var markers: [CGRect] = []
        var labels: [(name: String, rect: CGRect)] = []
        var matched: MeetingApp?
        var localName: String?
        var matchedBundle = ""
        var matchedPID: pid_t = 0
        var matchedWindow: AXUIElement?

        hostLoop: for bundleID in meetingHostBundleIDs {
            guard let running = NSRunningApplication
                .runningApplications(withBundleIdentifier: bundleID).first else { continue }
            let app = AXUIElementCreateApplication(running.processIdentifier)
            // Native web hosts hand out their DOM tree only once asked; harmless
            // on browsers, which already expose it.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            var windows = Self.axElements(app, kAXWindowsAttribute as String)
            if windows.isEmpty, let focused = Self.axElement(app, kAXFocusedWindowAttribute as String) {
                windows = [focused]
            }
            for provider in providers {
                var areas: [AXUIElement] = []
                var hostWindow: AXUIElement?
                for window in windows {
                    let before = areas.count
                    Self.collectWebAreas(window, provider: provider,
                                         bundleID: bundleID, into: &areas)
                    if areas.count > before { hostWindow = window }
                }
                guard !areas.isEmpty else { continue }
                matched = provider
                matchedBundle = bundleID
                matchedPID = running.processIdentifier
                matchedWindow = hostWindow
                let browserTeams = provider == .microsoftTeams
                    && !provider.nativeBundleIDs.contains(bundleID)
                for area in areas {
                    Self.collectMarkersAndLabels(area, provider: provider,
                                                 classMarkers: !browserTeams,
                                                 markers: &markers, labels: &labels,
                                                 localName: &localName)
                }
                break hostLoop
            }
        }
        guard let provider = matched else {
            #if DEBUG
            if manual { logger.info("SV(ax): no supported meeting web area found") }
            #endif
            return
        }
        localNameLock.withLock {
            detectedProvider = provider
            if let localName { detectedLocalName = localName }
        }

        var names: [String] = []
        let browserTeams = provider == .microsoftTeams
            && !provider.nativeBundleIDs.contains(matchedBundle)
        if browserTeams,
           let window = matchedWindow,
           let windowFrame = Self.frame(window),
           let spoken = Self.teamsBrowserSpeaker(
            labels: labels, localName: localName, window: windowFrame, pid: matchedPID) {
            names = [spoken]
        }
        for marker in markers where !browserTeams {
            let name: String?
            switch provider.speakerMatch {
            case .nearestCorner:
                let nearest = Self.nearestName(to: marker, labels: labels)
                name = (nearest?.distance ?? .greatestFiniteMagnitude) <= maxCornerDistance
                    ? nearest?.name : nil
            case .containment:
                let inside = labels.filter {
                    marker.contains(CGPoint(x: $0.rect.midX, y: $0.rect.midY))
                }
                name = Self.nearestName(to: marker, labels: inside)?.name
            }
            guard let name, !names.contains(name) else { continue }
            names.append(name)
        }

        // Multiple simultaneous speakers split confidence, so overlapping talk
        // stays ambiguous (and the strict gate leaves it unlabeled).
        let now = Date()
        let confidence = 1.0 / Double(max(1, names.count))
        for name in names {
            timeline.add(ActiveSpeakerSample(time: now, name: name, confidence: confidence))
        }

        #if DEBUG
        if manual || !names.isEmpty {
            logger.info("SV(ax): [\(matched?.label ?? "?", privacy: .public)] speakers=[\(names.joined(separator: ", "), privacy: .public)] markers=\(markers.count, privacy: .public) labels=\(labels.count, privacy: .public)")
        }
        #endif
    }

    // MARK: - Zoom desktop (no marker, so infer by elimination)

    /// Weight for a name we reasoned our way to rather than saw marked. Real
    /// marker evidence outvotes it wherever both exist.
    private static let inferredConfidence = 0.5

    private static let zoomDesktopBundleID = "us.zoom.xos"

    private struct ZoomDesktopTile {
        var unmuted: Bool
        var frame: CGRect
    }

    /// Who the desktop app is highlighting, or the only person who could be
    /// talking when the border cannot be seen.
    private func zoomDesktopSpeaker() -> (name: String, confidence: Double)? {
        guard let snapshot = zoomDesktopSnapshot() else { return nil }
        // Two people: the meeting audio is the other person. Zoom draws no
        // green border in that layout.
        if let only = snapshot.candidate, snapshot.remotes == 1 {
            return (only, Self.inferredConfidence)
        }
        if let outlined = outlinedSpeaker(tiles: snapshot.tiles, mine: snapshot.mine,
                                         window: snapshot.window, windowID: snapshot.windowID) {
            return (outlined, 0.9)
        }
        if let candidate = snapshot.candidate {
            return (candidate, Self.inferredConfidence)
        }
        return nil
    }

    /// The tile with Zoom's green speaking border, ignoring your own tile.
    private func outlinedSpeaker(tiles: [String: ZoomDesktopTile], mine: String,
                                 window: CGRect, windowID: CGWindowID?) -> String? {
        guard let windowID, let image = Self.captureZoomWindow(windowID),
              image.width > 0, window.width > 0 else { return nil }
        let scale = CGFloat(image.width) / window.width
        var scores: [(name: String, green: Int)] = []
        for (name, tile) in tiles where name.caseInsensitiveCompare(mine) != .orderedSame {
            let count = Self.greenBorderCount(image, tile: tile.frame, window: window, scale: scale)
            scores.append((name, count))
        }
        scores.sort { $0.green > $1.green }
        guard let best = scores.first, best.green >= 10 else { return nil }
        let runner = scores.dropFirst().first?.green ?? 0
        guard best.green > runner * 2 else { return nil }
        return best.name
    }

    /// The only remote participant who could be producing the meeting audio right
    /// now, or nil when that's ambiguous.
    private func zoomDesktopSnapshot()
    -> (tiles: [String: ZoomDesktopTile], mine: String, window: CGRect, windowID: CGWindowID?, remotes: Int, candidate: String?)? {
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: Self.zoomDesktopBundleID).first else {
            return nil
        }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        // Zoom hands out its tile tree only to clients that announce themselves,
        // so ask here rather than relying on another scan having done it.
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windows = Self.axElements(element, kAXWindowsAttribute as String)
        if windows.isEmpty,
           let focused = Self.axElement(element, kAXFocusedWindowAttribute as String) {
            windows = [focused]
        }

        var tiles: [String: ZoomDesktopTile] = [:]
        var meetingWindow: CGRect = .zero
        for window in windows {
            var found: [String: ZoomDesktopTile] = [:]
            let bounds = Self.frame(window) ?? .zero
            Self.collectZoomTiles(window, windowFrame: bounds, into: &found)
            guard found.count > tiles.count else { continue }
            tiles = found
            meetingWindow = bounds
        }
        guard !tiles.isEmpty, meetingWindow.width > 0 else { return nil }
        let windowID = Self.zoomWindowID(pid: app.processIdentifier)

        // Your own tile carries your name like anyone else's, so it has to be
        // excluded by name. Failing that the call just looks ambiguous, which
        // costs a label rather than inventing a wrong one.
        let account = (localName ?? NSFullUserName())
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let mine = tiles.keys.first {
            $0.caseInsensitiveCompare(account) == .orderedSame
        } ?? account
        let remotes = tiles.filter { $0.key.caseInsensitiveCompare(mine) != .orderedSame }
        let candidate: String?
        if remotes.isEmpty {
            candidate = nil
        } else if remotes.count == 1 {
            candidate = remotes.first?.key
        } else {
            let unmuted = remotes.filter { $0.value.unmuted }
            candidate = unmuted.count == 1 ? unmuted.first?.key : nil
        }
        return (tiles, mine, meetingWindow, windowID, remotes.count, candidate)
    }

    #if DEBUG
    /// Writes what the Zoom desktop fallback currently concludes, and the tiles it
    /// based that on, to a file. Exercises the same code the live scan uses.
    func debugDumpZoomDesktop() {
        queue.async { [weak self] in
            guard let self else { return }
            let url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("thread-zoom-desktop.txt")
            let stamp = ISO8601DateFormatter().string(from: Date())
            var text = "===== ZOOM DESKTOP \(stamp) =====\n"
            if let app = NSRunningApplication
                .runningApplications(withBundleIdentifier: Self.zoomDesktopBundleID).first {
                let element = AXUIElementCreateApplication(app.processIdentifier)
                let windows = Self.axElements(element, kAXWindowsAttribute as String)
                text += "windows=\(windows.count)\n"
                for window in windows {
                    var found: [String: ZoomDesktopTile] = [:]
                    Self.collectZoomTiles(window, windowFrame: Self.frame(window) ?? .zero, into: &found)
                    let title = Self.axString(window, kAXTitleAttribute as String) ?? ""
                    let identifier = Self.axString(window, "AXIdentifier") ?? "<none>"
                    text += "  window \"\(title)\" id=\(identifier)"
                    text += " meetingWindow=\(Self.isZoomMeetingWindow(window)) tiles=\(found.count)\n"
                }
            } else {
                text += "zoom.us not running\n"
            }
            if let snapshot = self.zoomDesktopSnapshot() {
                text += "mine=\"\(snapshot.mine)\"\n"
                for (name, tile) in snapshot.tiles.sorted(by: { $0.key < $1.key }) {
                    text += "  tile \"\(name)\" \(tile.unmuted ? "unmuted" : "muted")\n"
                }
                text += "candidate=\(snapshot.candidate.map { "\"\($0)\"" } ?? "none")\n"
            } else {
                text += "no Zoom desktop meeting window with participant tiles\n"
            }
            if let handle = try? FileHandle(forWritingTo: url) {
                handle.seekToEndOfFile()
                handle.write(Data(text.utf8))
                try? handle.close()
            } else {
                try? text.write(to: url, atomically: true, encoding: .utf8)
            }
        }
    }
    #endif

    private static func isZoomMeetingWindow(_ window: AXUIElement) -> Bool {
        if let identifier = axString(window, "AXIdentifier") {
            return identifier == "zm.meeting.window.main"
        }
        return axString(window, kAXTitleAttribute as String) == "Zoom Meeting"
    }

    /// Zoom describes each participant tile as "Paul Grant, Computer audio muted,
    /// Video off", so the name and the audio state come from one string. The
    /// frame is the video box around that label, which is what the green border
    /// outlines.
    private static func collectZoomTiles(_ root: AXUIElement, windowFrame: CGRect,
                                        into result: inout [String: ZoomDesktopTile]) {
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 4_000 {
            let (element, depth) = queue[index]
            index += 1
            let description = axString(element, kAXDescriptionAttribute as String) ?? ""
            if description.contains(", Computer audio ") {
                let parts = description.split(separator: ",").map {
                    $0.trimmingCharacters(in: .whitespaces)
                }
                if let name = parts.first, !name.isEmpty, let rect = tileFrame(around: element, window: windowFrame) {
                    let unmuted = description.contains("Computer audio unmuted")
                    let previous = result[name]
                    if previous == nil || rect.width > previous!.frame.width {
                        result[name] = ZoomDesktopTile(unmuted: (previous?.unmuted ?? false) || unmuted, frame: rect)
                    } else if unmuted, var kept = previous {
                        kept.unmuted = true
                        result[name] = kept
                    }
                }
            }
            guard depth < 40 else { continue }
            for child in axElements(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
    }

    /// The video box around this name. The smallest box that is big enough to
    /// be a tile, and not the whole meeting window.
    private static func tileFrame(around element: AXUIElement, window: CGRect) -> CGRect? {
        var node: AXUIElement? = element
        var best: CGRect?
        for _ in 0..<10 {
            guard let current = node, let rect = frame(current) else { break }
            let coversWindow = window.width > 0
                && rect.width > window.width * 0.9
                && rect.height > window.height * 0.75
            if !coversWindow, rect.width >= 80, rect.height >= 64 {
                if best == nil || rect.width * rect.height < best!.width * best!.height {
                    best = rect
                }
            }
            node = axElement(current, kAXParentAttribute as String)
        }
        return best
    }

    /// The largest on-screen window belonging to the Zoom app.
    private static func zoomWindowID(pid: pid_t) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var best: CGWindowID?
        var bestArea: CGFloat = 0
        for window in info {
            guard let owner = window[kCGWindowOwnerPID as String] as? Int32, owner == pid else { continue }
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { continue }
            let area = bounds.width * bounds.height
            guard area > bestArea, let number = window[kCGWindowNumber as String] as? UInt32 else { continue }
            bestArea = area
            best = number
        }
        return best
    }

    /// One picture of the Zoom meeting window. Nil when screen recording is off.
    private static func captureZoomWindow(_ id: CGWindowID) -> CGImage? {
        let gate = DispatchSemaphore(value: 0)
        var shot: CGImage?
        Task {
            defer { gate.signal() }
            guard let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
                  let window = content.windows.first(where: { $0.windowID == id }) else { return }
            let filter = SCContentFilter(desktopIndependentWindow: window)
            let config = SCStreamConfiguration()
            config.width = max(1, Int(window.frame.width))
            config.height = max(1, Int(window.frame.height))
            config.showsCursor = false
            shot = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
            _ = gate.wait(timeout: .now() + 0.8)
        return shot
    }

    /// How many samples along a tile's edge are Zoom's speaking green.
    private static func greenBorderCount(_ image: CGImage, tile: CGRect, window: CGRect, scale: CGFloat) -> Int {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let width = image.width
        let height = image.height
        let rowBytes = image.bytesPerRow
        let channels = max(image.bitsPerPixel / 8, 4)
        let left = Int(((tile.minX - window.minX) * scale).rounded()) - 6
        let top = Int(((tile.minY - window.minY) * scale).rounded()) - 6
        let right = Int(((tile.maxX - window.minX) * scale).rounded()) + 6
        let bottom = Int(((tile.maxY - window.minY) * scale).rounded()) + 6
        guard right - left > 16, bottom - top > 16 else { return 0 }
        var green = 0
        let steps = 36
        for step in 0..<steps {
            let x = left + (right - left) * step / max(steps - 1, 1)
            let y = top + (bottom - top) * step / max(steps - 1, 1)
            for inset in 0..<8 {
                if isZoomGreen(bytes, x: x, y: top + inset, width: width, height: height, rowBytes: rowBytes, channels: channels) { green += 1 }
                if isZoomGreen(bytes, x: x, y: bottom - inset, width: width, height: height, rowBytes: rowBytes, channels: channels) { green += 1 }
                if isZoomGreen(bytes, x: left + inset, y: y, width: width, height: height, rowBytes: rowBytes, channels: channels) { green += 1 }
                if isZoomGreen(bytes, x: right - inset, y: y, width: width, height: height, rowBytes: rowBytes, channels: channels) { green += 1 }
            }
        }
        return green
    }

    private static func isZoomGreen(_ bytes: UnsafePointer<UInt8>, x: Int, y: Int,
                                   width: Int, height: Int, rowBytes: Int, channels: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let pixel = bytes + y * rowBytes + x * channels
        let blue = Int(pixel[0])
        let green = Int(pixel[1])
        let red = Int(pixel[2])
        return green > 130 && green > red + 40 && green > blue + 20 && red < 190
    }

    /// Teams in a browser lights a purple border around the person talking.
    /// The Teams app keeps its own class markers and does not use this.
    private static func teamsBrowserSpeaker(
        labels: [(name: String, rect: CGRect)], localName: String?,
        window: CGRect, pid: pid_t
    ) -> String? {
        guard let windowID = windowID(pid: pid, matching: window),
              let image = captureZoomWindow(windowID),
              image.width > 0, window.width > 0 else { return nil }
        let scale = CGFloat(image.width) / window.width
        var scores: [(name: String, purple: Int)] = []
        for label in labels {
            if let localName, label.name.caseInsensitiveCompare(localName) == .orderedSame { continue }
            let tile = tileFrame(around: label.rect)
            let count = purpleBorderCount(image, tile: tile, window: window, scale: scale)
            scores.append((label.name, count))
        }
        scores.sort { $0.purple > $1.purple }
        guard let best = scores.first, best.purple >= 12 else { return nil }
        let runner = scores.dropFirst().first?.purple ?? 0
        guard best.purple > runner * 2 else { return nil }
        return best.name
    }

    /// The name sits at the bottom of a gallery tile. A text-sized label is
    /// grown upward into that tile. A box that is already the tile is kept.
    private static func tileFrame(around name: CGRect) -> CGRect {
        if name.width > 64, name.height > 64 { return name.insetBy(dx: -6, dy: -6) }
        let side = max(name.width * 2.6, 92)
        let height = side * 1.15
        return CGRect(x: name.midX - side / 2, y: name.maxY - height + 6,
                      width: side, height: height)
    }

    private static func windowID(pid: pid_t, matching frame: CGRect) -> CGWindowID? {
        guard let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        var best: CGWindowID?
        var bestDelta = CGFloat.greatestFiniteMagnitude
        for window in info {
            guard let owner = window[kCGWindowOwnerPID as String] as? Int32, owner == pid else { continue }
            guard let raw = window[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  bounds.width > 200, bounds.height > 200 else { continue }
            let delta = abs(bounds.width - frame.width) + abs(bounds.height - frame.height)
            guard delta < bestDelta, let number = window[kCGWindowNumber as String] as? UInt32 else { continue }
            bestDelta = delta
            best = number
        }
        return bestDelta < 120 ? best : nil
    }

    private static func purpleBorderCount(_ image: CGImage, tile: CGRect, window: CGRect, scale: CGFloat) -> Int {
        guard let data = image.dataProvider?.data, let bytes = CFDataGetBytePtr(data) else { return 0 }
        let width = image.width
        let height = image.height
        let rowBytes = image.bytesPerRow
        let channels = max(image.bitsPerPixel / 8, 4)
        let left = Int(((tile.minX - window.minX) * scale).rounded()) - 4
        let top = Int(((tile.minY - window.minY) * scale).rounded()) - 4
        let right = Int(((tile.maxX - window.minX) * scale).rounded()) + 4
        let bottom = Int(((tile.maxY - window.minY) * scale).rounded()) + 4
        guard right - left > 16, bottom - top > 16 else { return 0 }
        var purple = 0
        let steps = 28
        for step in 0..<steps {
            let x = left + (right - left) * step / max(steps - 1, 1)
            let y = top + (bottom - top) * step / max(steps - 1, 1)
            for inset in 0..<6 {
                if isTeamsPurple(bytes, x: x, y: top + inset, width: width, height: height, rowBytes: rowBytes, channels: channels) { purple += 1 }
                if isTeamsPurple(bytes, x: x, y: bottom - inset, width: width, height: height, rowBytes: rowBytes, channels: channels) { purple += 1 }
                if isTeamsPurple(bytes, x: left + inset, y: y, width: width, height: height, rowBytes: rowBytes, channels: channels) { purple += 1 }
                if isTeamsPurple(bytes, x: right - inset, y: y, width: width, height: height, rowBytes: rowBytes, channels: channels) { purple += 1 }
            }
        }
        return purple
    }

    /// Teams' speaking outline is purple, or a lighter lilac, on the tile edge.
    private static func isTeamsPurple(_ bytes: UnsafePointer<UInt8>, x: Int, y: Int,
                                     width: Int, height: Int, rowBytes: Int, channels: Int) -> Bool {
        guard x >= 0, y >= 0, x < width, y < height else { return false }
        let pixel = bytes + y * rowBytes + x * channels
        let blue = Int(pixel[0])
        let green = Int(pixel[1])
        let red = Int(pixel[2])
        let solid = blue > 150 && blue > green + 28 && blue > red + 12 && red > 70 && green < 210
        let lilac = blue > 185 && red > 145 && green > 130 && blue > green + 8 && blue >= red
        return solid || lilac
    }

    // MARK: - Meeting DOM traversal

    /// Whether one of `signatures` appears in a class list near the top of this
    /// web area. Kept shallow so testing an unrelated page costs almost nothing.
    private static func hasDOMSignature(_ webArea: AXUIElement, _ signatures: [String]) -> Bool {
        guard !signatures.isEmpty else { return false }
        var queue: [(AXUIElement, Int)] = [(webArea, 0)]
        var index = 0
        while index < queue.count, index < 400 {
            let (element, depth) = queue[index]
            index += 1
            if let classList = axString(element, "AXDOMClassList") {
                let tokens = classList.split(separator: " ").map(String.init)
                if tokens.contains(where: signatures.contains) { return true }
            }
            guard depth < 6 else { continue }
            for child in axElements(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
        return false
    }

    private static func collectWebAreas(_ root: AXUIElement, provider: MeetingApp,
                                        bundleID: String,
                                        into result: inout [AXUIElement]) {
        let isNativeHost = provider.nativeBundleIDs.contains(bundleID)
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 8_000 {
            let (element, depth) = queue[index]
            index += 1
            if axString(element, kAXRoleAttribute as String) == "AXWebArea" {
                let url = axString(element, "AXURL") ?? ""
                let title = (axString(element, kAXTitleAttribute as String) ?? "").lowercased()
                if isNativeHost
                    || provider.urlSubstrings.contains(where: url.contains)
                    || provider.titleHints.contains(where: title.contains)
                    || hasDOMSignature(element, provider.domSignatures) {
                    result.append(element)
                }
                continue // don't descend into a web area while searching for it
            }
            guard depth < 30 else { continue }
            for child in axElements(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
    }

    /// A single pass over a meeting web area collecting speaking-marker
    /// rectangles and participant name-label rectangles.
    private static func collectMarkersAndLabels(
        _ root: AXUIElement, provider: MeetingApp,
        classMarkers: Bool = true,
        markers: inout [CGRect], labels: inout [(name: String, rect: CGRect)],
        localName: inout String?
    ) {
        let speaking = provider.speakingClasses
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 8_000 {
            let (element, depth) = queue[index]
            index += 1

            if let classList = axString(element, "AXDOMClassList") {
                let tokens = Set(classList.split(separator: " ").map(String.init))
                let speakingHere = classMarkers && (!tokens.isDisjoint(with: speaking)
                    || (provider == .zoom && Self.zoomSpeakingToken(tokens)))
                if speakingHere, let rect = frame(element), rect.width > 0 {
                    markers.append(rect)
                    // The name is drawn on the tile, often just outside the
                    // video rectangle. Put that name on the highlight itself
                    // so the match does not depend on the name's own box.
                    if provider == .zoom, let name = zoomSpeakerName(from: element) {
                        labels.append((name, rect))
                    }
                }
            }

            let role = axString(element, kAXRoleAttribute as String) ?? ""
            let text = firstNonEmpty(
                axString(element, kAXDescriptionAttribute as String),
                axString(element, kAXTitleAttribute as String),
                axString(element, kAXValueAttribute as String)
            )
            if let name = participantName(text, provider: provider, role: role),
               let rect = frame(element), rect.width > 0,
               provider.labelAncestorClass.map({ hasAncestorClass(element, $0) }) ?? true {
                labels.append((name, rect))
            }
            if provider == .microsoftTeams, let mine = Self.selfTileName(text) {
                localName = mine
            }

            guard depth < 40 else { continue }
            for child in axElements(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
    }

    /// Gallery and speaker view do not share one class. A highlighted Zoom tile
    /// carries one of these fragments on the frame, the wrap, or the speaking icon.
    private static func zoomSpeakingToken(_ tokens: Set<String>) -> Bool {
        for token in tokens {
            if token.contains("voip-speaking") || token.contains("speaker-active") { return true }
            if token.contains("video-frame") && token.hasSuffix("--active") { return true }
        }
        return false
    }

    /// The display name in the same Zoom tile as the highlight. The label sits
    /// under the video, so a point-in-rectangle test on the video misses it.
    private static func zoomSpeakerName(from marker: AXUIElement) -> String? {
        var node: AXUIElement? = marker
        var tile: AXUIElement?
        for _ in 0..<12 {
            guard let current = node else { break }
            if let classList = axString(current, "AXDOMClassList"),
               classList.contains("video-avatar"),
               !classList.contains("avatar-footer") {
                tile = current
                break
            }
            node = axElement(current, kAXParentAttribute as String)
        }
        guard let tile else { return nil }
        var queue: [(AXUIElement, Int)] = [(tile, 0)]
        var index = 0
        var fallback: String?
        while index < queue.count, index < 60 {
            let (element, depth) = queue[index]
            index += 1
            let role = axString(element, kAXRoleAttribute as String) ?? ""
            let text = firstNonEmpty(
                axString(element, kAXValueAttribute as String),
                axString(element, kAXDescriptionAttribute as String),
                axString(element, kAXTitleAttribute as String)
            )
            if let name = participantName(text, provider: .zoom, role: role) {
                let own = axString(element, "AXDOMClassList") ?? ""
                let parent = axElement(element, kAXParentAttribute as String)
                let parentClass = parent.flatMap { axString($0, "AXDOMClassList") } ?? ""
                if own.contains("avatar-footer") || parentClass.contains("avatar-footer") {
                    return name
                }
                if fallback == nil { fallback = name }
            }
            guard depth < 8 else { continue }
            for child in axElements(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
        return fallback
    }

    /// Whether any class list on this element's ancestors contains `substring`.
    private static func hasAncestorClass(_ element: AXUIElement, _ substring: String,
                                        levels: Int = 5) -> Bool {
        var current: AXUIElement? = element
        var level = 0
        while let node = current, level < levels {
            if let classList = axString(node, "AXDOMClassList"), classList.contains(substring) {
                return true
            }
            current = axElement(node, kAXParentAttribute as String)
            level += 1
        }
        return false
    }

    /// The name label nearest the marker's BOTTOM-LEFT corner. Meet anchors the
    /// name at the tile's bottom-left, and the marker shares the tile, so corner
    /// proximity maps the indicator to its person even when the marker is the
    /// whole spotlighted tile (whose center would sit closer to another tile).
    private static func nearestName(
        to marker: CGRect, labels: [(name: String, rect: CGRect)]
    ) -> (name: String, distance: CGFloat)? {
        let corner = CGPoint(x: marker.minX, y: marker.maxY) // AX origin is top-left
        var best: (name: String, distance: CGFloat)?
        for label in labels {
            let center = CGPoint(x: label.rect.midX, y: label.rect.midY)
            let distance = hypot(corner.x - center.x, corner.y - center.y)
            if best == nil || distance < best!.distance { best = (label.name, distance) }
        }
        return best
    }

    /// Your own display name as Teams writes it on your tile: "Myself video,
    /// James Barker, Unmuted, Has context menu". Knowing it outright beats voting
    /// on whichever name glowed while you talked — and on Teams that vote is
    /// actively wrong, since your tile carries no name label of its own, so a
    /// marker on it resolves to whoever's label sits nearest.
    private static func selfTileName(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.lowercased().hasPrefix("myself") else { return nil }
        let fields = text.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard fields.count >= 2 else { return nil }
        let name = fields[1]
        guard name.count >= 2, name.count <= 40,
              (1...4).contains(name.split(separator: " ").count),
              name.rangeOfCharacter(from: .letters) != nil else { return nil }
        return name
    }

    /// Normalizes an element's text into a participant display name, or nil if it
    /// isn't one. Meet names are 2–3 capitalized words (its chrome — "Turn on
    /// captions" — has lowercased words). Teams appends "(Unverified)"/"(EXT)"
    /// and allows lowercase handles ("itai"), so we strip a trailing parenthetical
    /// and require a text node: its app bar and meeting toolbar are full of
    /// name-shaped button labels ("Apps", "Notes", "Calendar") that would
    /// otherwise compete with real participants for the nearest-label match.
    private static func participantName(_ raw: String, provider: MeetingApp,
                                        role: String) -> String? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains("\n") else { return nil }
        if provider == .microsoftTeams, role != "AXStaticText" { return nil }

        if provider == .microsoftTeams, let paren = text.range(of: " (", options: .backwards) {
            text = String(text[text.startIndex..<paren.lowerBound])
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard text.count >= 2, text.count <= 40 else { return nil }
        guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
        let lower = text.lowercased()
        if lower.contains("meet -") || lower.contains("gemini") { return nil }
        let tokens = text.split(separator: " ").map(String.init)

        switch provider {
        case .googleMeet:
            if let room = Self.roomLabel(text) { return room }
            guard (2...3).contains(tokens.count) else { return nil }
            for token in tokens {
                guard let first = token.first, first.isUppercase else { return nil }
            }
        case .zoom:
            guard role == "AXStaticText" || role.isEmpty else { return nil }
            guard (1...4).contains(tokens.count) else { return nil }
            guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
            let chrome: Set<String> = [
                "end", "participants", "chat", "mute", "unmute", "share", "record",
                "more", "react", "reactions", "leave", "stop", "video", "audio",
                "security", "apps", "breakout", "rooms", "host",
            ]
            if tokens.contains(where: { chrome.contains($0.lowercased()) }) { return nil }
        case .microsoftTeams:
            guard (1...4).contains(tokens.count) else { return nil }
            guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
            let controls: Set<String> = [
                "mic", "camera", "chat", "people", "raise", "react", "view", "more",
                "leave", "share", "mute", "unmute", "encryption", "status",
                "recording", "transcription", "content", "reactions", "hand",
                "background", "captions", "shared",
            ]
            if tokens.contains(where: { controls.contains($0.lowercased()) }) { return nil }
        }
        return text
    }

    /// A Meet room tile, such as "Boston (19, C11)". The person rule rejects the number.
    private static func roomLabel(_ text: String) -> String? {
        let words = text.split(separator: " ").map(String.init)
        guard (1...6).contains(words.count), text.count <= 40 else { return nil }
        guard text.rangeOfCharacter(from: .decimalDigits) != nil else { return nil }
        guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
        let lower = text.lowercased()
        if lower.contains("meet -") || lower.contains("gemini") || lower.contains("microphone") {
            return nil
        }
        let named = words.contains { word in
            guard let first = word.first, first.isLetter, word.count >= 2 else { return false }
            let word = word.lowercased()
            return word != "am" && word != "pm"
        }
        guard named else { return nil }
        return text
    }

    // MARK: - AX helpers

    private static func frame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(), CFGetTypeID(sizeRef) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        AXValueGetValue(posRef as! AXValue, .cgPoint, &point)
        AXValueGetValue(sizeRef as! AXValue, .cgSize, &size)
        return CGRect(origin: point, size: size)
    }

    private static func axElement(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func axElements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let array = value as? [AXUIElement] else { return [] }
        return array
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value else { return nil }
        if let s = value as? String { return s }
        if let n = value as? NSNumber { return n.stringValue }
        if let a = value as? [String] { return a.joined(separator: " ") }
        return nil
    }

    private static func firstNonEmpty(_ values: String?...) -> String {
        for value in values {
            if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return value
            }
        }
        return ""
    }
}
