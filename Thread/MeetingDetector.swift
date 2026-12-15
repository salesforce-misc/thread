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
import Combine

struct DetectedMeeting: Equatable {
    let source: String   // e.g. "Google Meet"
    let title: String    // human name from the tab, e.g. "My Event"
    let code: String     // meeting code, e.g. "abc-defg-hij"
    let url: String
    let isInCall: Bool   // true once joined; false while on the pre-join/lobby screen
    /// Asset name for the meeting app icon.
    let icon: String
}

/// What the window shows while Chrome is being watched. A solo Meet still
/// passes through lobby → in call → ended; this does not count participants.
enum MeetingPresence: Equatable {
    case looking
    case lobby(title: String, code: String)
    case inCall(title: String, code: String)
    case ended(title: String)
    case needsChromePermission
    /// Chrome answered, but not with a room. The text is the reason, shown as-is.
    case missed(String)

    var label: String {
        switch self {
        case .looking:
            return "Watching Chrome for a Google Meet"
        case .lobby(let title, let code):
            return "Meet detected · lobby · \(Self.display(title, code))"
        case .inCall(let title, let code):
            return "In the meeting · \(Self.display(title, code))"
        case .ended(let title):
            return "Meeting ended · \(title)"
        case .needsChromePermission:
            return "Allow Thread to control Chrome in Privacy & Security › Automation"
        case .missed(let reason):
            return reason
        }
    }

    private static func display(_ title: String, _ code: String) -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? code : trimmed
    }
}

struct TabInfo: Sendable {
    let url: String
    let title: String
}

private final class BrowserTabBuckets: @unchecked Sendable {
    var chrome: [TabInfo] = []
    var safari: [TabInfo] = []
    var failures: [(name: String, code: Int, message: String?)] = []
}

/// Firefox has no tab list in AppleScript. The address bar is enough: one
/// window, one URL, read from the toolbar without walking the page.
enum FirefoxTabs {
    private static var prepared: Set<pid_t> = []
    private static let cacheLock = NSLock()
    private static var cached: [TabInfo] = []

    /// The last address bar we read. Used while a recording is running so this
    /// walk does not sit on the thread that delivers the transcript.
    static func cachedTabs() -> [TabInfo] {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return cached
    }

    static func current() -> [TabInfo] {
        guard let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: "org.mozilla.firefox").first else { return [] }
        let app = AXUIElementCreateApplication(running.processIdentifier)
        // Leave Firefox's accessibility mode off. Turning it on kept the page
        // rebuilding and the microphone pause never cleared.
        if prepared.insert(running.processIdentifier).inserted {
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanFalse)
        }
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return [] }
        var tabs: [TabInfo] = []
        for window in windows {
            guard let url = pageURL(in: window) else { continue }
            tabs.append(TabInfo(url: normalized(url), title: pageTitle(of: window)))
        }
        cacheLock.lock()
        cached = tabs
        cacheLock.unlock()
        return tabs
    }

    private static func pageTitle(of window: AXUIElement) -> String {
        var title = text(window, kAXTitleAttribute as String) ?? ""
        let suffixes = [" — Mozilla Firefox", " – Mozilla Firefox", " - Mozilla Firefox"]
        for suffix in suffixes where title.hasSuffix(suffix) {
            title = String(title.dropLast(suffix.count))
        }
        return title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The loaded address. Stays in the toolbar, so the page itself is not walked.
    private static func pageURL(in window: AXUIElement) -> String? {
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var index = 0
        while index < queue.count, index < 80 {
            let (element, depth) = queue[index]
            index += 1
            if let value = text(element, kAXValueAttribute as String), isAddress(value) {
                return value
            }
            if let value = text(element, "AXURL"), isAddress(value) {
                return value
            }
            guard depth < 6 else { continue }
            if text(element, kAXRoleAttribute as String) == "AXWebArea" { continue }
            var childrenRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
                  let children = childrenRef as? [AXUIElement] else { continue }
            queue.append(contentsOf: children.map { ($0, depth + 1) })
        }
        return nil
    }

    private static func isAddress(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") { return true }
        return trimmed.contains("meet.google.com/") || trimmed.contains("zoom.us/")
    }

    private static func normalized(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") { return trimmed }
        return "https://\(trimmed)"
    }

    private static func text(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        if let string = ref as? String { return string }
        if let url = ref as? URL { return url.absoluteString }
        return nil
    }
}

/// Reads one browser's open tabs via AppleScript. The script runs off the click
/// thread. A failed read is an error, not an empty tab list.
final class BrowserTabsReader: @unchecked Sendable {
    private var script: NSAppleScript?
    private let source: String
    private let queue = DispatchQueue(label: "com.thread.browser-tabs")
    private let lock = NSLock()
    private var busy = false

    /// Chrome exposes `title`. Safari exposes `name`.
    init(application: String, tabTitleProperty: String) {
        source = """
        tell application "\(application)"
            set out to ""
            repeat with w in windows
                repeat with t in tabs of w
                    try
                        set u to URL of t
                        set n to \(tabTitleProperty) of t
                        set out to out & u & tab & n & linefeed
                    end try
                end repeat
            end repeat
            return out
        end tell
        """
    }

    /// Reads all tabs. Calls back with either the tabs or an AppleScript error.
    /// A read already running reports an error so the caller keeps the last answer.
    func read(completion: @escaping @Sendable ([TabInfo]?, Int?, String?) -> Void) {
        lock.lock()
        if busy {
            lock.unlock()
            completion(nil, 1, "busy")
            return
        }
        busy = true
        lock.unlock()
        queue.async { [self] in
            defer {
                lock.lock()
                busy = false
                lock.unlock()
            }
            if script == nil { script = NSAppleScript(source: source) }
            guard let script else {
                completion(nil, 1, "Could not compile the browser script")
                return
            }
            var errorInfo: NSDictionary?
            let result = script.executeAndReturnError(&errorInfo)
            if let errorInfo {
                let code = errorInfo["NSAppleScriptErrorNumber"] as? Int ?? 0
                let message = errorInfo["NSAppleScriptErrorMessage"] as? String
                completion(nil, code, message)
                return
            }
            let joined = result.stringValue ?? ""
            let tabs = joined
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { line -> TabInfo in
                    let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
                    let url = parts.first.map(String.init) ?? ""
                    let title = parts.count > 1 ? String(parts[1]) : ""
                    return TabInfo(url: url, title: title)
                }
            completion(tabs, nil, nil)
        }
    }
}

/// Holds a Chrome tab read so the completion can fill it from the main thread.
private final class TabRead: @unchecked Sendable {
    var urls: [String] = []
    var unknown = false
}

/// Detects an active Google Meet call by checking whether Chrome is running and
/// has a tab whose URL is a real Meet room (not the landing page). Polls on a
/// timer and publishes an armed `DetectedMeeting` for the UI to act on.
@MainActor
final class MeetingDetector: ObservableObject {

    @Published private(set) var detected: DetectedMeeting?
    /// Icon for the meeting prompt. Stays on Zoom or Meet through the end prompt.
    @Published private(set) var meetingIcon = "GoogleMeet"
    @Published private(set) var presence: MeetingPresence = .looking
    /// The notch prompt for a room appearing or ending.
    @Published private(set) var notchPrompt: MeetingNotchPrompt?
    /// Bumped on every offer so the same prompt (End, dismissed, End again) still shows.
    @Published private(set) var notchPromptID = 0
    /// Bumped when a false End prompt should go away (the same room is still open).
    @Published private(set) var clearEndPromptID = 0
    /// Stops a recording that is still running. Set by the app. `stop` does
    /// nothing when nothing is recording.
    var endActiveRecording: () -> Void = {}
    /// True while a transcription is running. A room we are already recording
    /// does not get another Meeting Detected.
    var recordingIsActive: () -> Bool = { false }
    /// Shows the notch prompt even when the main window is closed. The window's
    /// own bridge is not alive then, so the detector has to hand the prompt over.
    var onNotchPrompt: (MeetingNotchPrompt) -> Void = { _ in }
    @Published private(set) var permissionHint: String?
    /// Room currently followed. A different code is a new meeting, not a fresh detect.
    private var trackedCode: String?
    private var pendingCode: String?
    private var offeredKey: String?
    /// Join from Home already starts the note. Swallow Meeting Detected until this time.
    private var quietDetectUntil: Date?
    /// Calendar call offered as Meeting Starting. Saying no also quiets Detected.
    struct StartingMeeting: Equatable {
        var id: String
        var title: String
        var detail: String
        var start: Date
        var end: Date
        var people: [String]
        var joinURL: URL?
        var icon: String
    }
    @Published private(set) var startingMeeting: StartingMeeting?
    private var dismissedStarting: Set<String> = []
    private var acceptedStarting: Set<String> = []
    private var offeredStartingID: String?

    private var pollTimer: Timer?
    /// Returns `.ended` to `.looking` after the call disappears, so the end
    /// stays on screen long enough to see.
    private var endReset: Task<Void, Never>?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var dismissedURLs: Set<String> = []
    /// Room codes the user already passed on, or that were up when they opened
    /// the note window. The same call must not ask to start again.
    private var dismissedCodes: Set<String> = []
    private let chromeReader = BrowserTabsReader(application: "Google Chrome", tabTitleProperty: "title")
    private let safariReader = BrowserTabsReader(application: "Safari", tabTitleProperty: "name")
    private var polling = false

    private let chromeBundleID = "com.google.Chrome"
    private let safariBundleID = "com.apple.Safari"
    private let firefoxBundleID = "org.mozilla.firefox"
    /// Nothing in a call. Chrome tab reads are the costly part, so this stays slow.
    private let idlePollInterval: TimeInterval = 8
    /// A room is open or just ended. End should not wait on the idle pace.
    private let livePollInterval: TimeInterval = 0.4
    private var pollInterval: TimeInterval = 8
    /// Set while the goodbye page is up. The room link is still there, so
    /// without this the next poll would treat it as a new meeting.
    private var leftPageURL: String?
    /// The room we followed, kept after End so closing the tab can prompt again.
    private var sessionCode: String?
    /// Room a live recording still belongs to after the tab drops its room
    /// link (Meet home, between End and the next call). A different code ends
    /// that note. The same code is a rejoin and does not.
    private var heldRecordingCode: String?
    /// When the room link first disappeared. Join navigates for a moment;
    /// that gap is not the end of the meeting.
    private var missingSince: Date?
    /// Goodbye-page read. The click thread never waits on it.
    private var leftCheckRunning = false
    /// Last finished answer. Kept only for the room that was asked about.
    private var leftAnswerCode: String?
    private var leftAnswerIsLeft = false
    /// Stable id for the Zoom app meeting that is open right now.
    private var zoomDesktopCode: String?
    /// Stable id for the Teams app call that is open right now.
    private var teamsDesktopCode: String?
    /// Stable id for the Teams call open in Chrome right now.
    private var teamsChromeCode: String?
    private var teamsLookRunning = false
    private var teamsLook: TeamsChromeMeeting.Look?
    private var zoomLookRunning = false

    // MARK: - Lifecycle

    func start() {
        stop()
        scheduleTimer()

        // Re-poll immediately when *Chrome specifically* launches or comes to the
        // front, so the meeting name resolves quickly after you join. We filter to
        // Chrome so unrelated app switches don't trigger extra polls.
        let center = NSWorkspace.shared.notificationCenter
        let watched = [chromeBundleID, safariBundleID, firefoxBundleID, "us.zoom.xos", "com.microsoft.teams2"]
        for name in [NSWorkspace.didActivateApplicationNotification,
                     NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didTerminateApplicationNotification] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                guard let id = app?.bundleIdentifier, watched.contains(id) else { return }
                Task { @MainActor in self?.poll() }
            }
            workspaceObservers.append(token)
        }

        poll()
    }

    func stop() {
        pollTimer?.invalidate()
        pollTimer = nil

        let center = NSWorkspace.shared.notificationCenter
        workspaceObservers.forEach { center.removeObserver($0) }
        workspaceObservers.removeAll()
    }

    /// A Join from Home is about to open the room and start the note itself.
    func quietNextDetection() {
        quietDetectUntil = Date().addingTimeInterval(90)
        notchPrompt = nil
    }

    /// Dismiss the current prompt and don't re-arm for the same room.
    func dismiss() {
        if let url = detected?.url { dismissedURLs.insert(url) }
        if let code = detected?.code ?? trackedCode { dismissedCodes.insert(code) }
        if let id = startingMeeting?.id { dismissedStarting.insert(id) }
        startingMeeting = nil
        notchPrompt = nil
        detected = nil
    }

    /// Meeting Starting was accepted. The note is being recorded, so neither
    /// card should ask again for this event or the room already open.
    func acceptStarting() {
        if let id = startingMeeting?.id { acceptedStarting.insert(id) }
        if let code = detected?.code ?? trackedCode { dismissedCodes.insert(code) }
        startingMeeting = nil
        notchPrompt = nil
        quietDetectUntil = Date().addingTimeInterval(90)
    }

    // MARK: - Polling

    /// Chrome's tab list, which still contains a meeting address after the user
    /// switches tabs. The mute button itself is only in the visible page.
    enum ChromeTabState { case present, absent, unknown }

    nonisolated static func chromeTabState(matching snippets: [String]) -> ChromeTabState {
        let reader = BrowserTabsReader(application: "Google Chrome", tabTitleProperty: "title")
        let box = TabRead()
        let sem = DispatchSemaphore(value: 0)
        let finish: @Sendable ([TabInfo]?, Int?, String?) -> Void = { tabs, code, _ in
            if code != nil || tabs == nil {
                box.unknown = true
            } else {
                box.urls = tabs?.map { $0.url.lowercased() } ?? []
            }
            sem.signal()
        }
        reader.read(completion: finish)
        if sem.wait(timeout: .now() + 1.5) == .timedOut { return .unknown }
        if box.unknown { return .unknown }
        let found = box.urls.contains { url in snippets.contains { url.contains($0) } }
        return found ? .present : .absent
    }

    private func poll() {
        guard !polling else { return }
        considerStarting()
        if let desktop = ZoomDesktopMeeting.current() {
            handleZoomDesktop(desktop)
            return
        }
        if zoomDesktopCode != nil {
            let code = zoomDesktopCode ?? "zoom-desktop"
            zoomDesktopCode = nil
            finish(title: detected?.title ?? "Zoom", code: code)
            return
        }
        if let teams = TeamsDesktopMeeting.current() {
            handleTeamsDesktop(teams)
            return
        }
        if teamsDesktopCode != nil {
            let code = teamsDesktopCode ?? "teams-desktop"
            teamsDesktopCode = nil
            finish(title: detected?.title ?? "Microsoft Teams", code: code)
            return
        }
        startTeamsChromeLookIfNeeded()
        if case .inCall(let teamsChrome) = teamsLook {
            handleTeamsChromeCall(teamsChrome)
            return
        }
        if teamsChromeCode != nil, isRunning(bundleID: chromeBundleID) {
            // A failed look does not end the call. Controls confirmed gone are
            // handled when that look finishes. The tab staying open is not enough.
            pacePoll()
            return
        }
        let chromeUp = isRunning(bundleID: chromeBundleID)
        let safariUp = isRunning(bundleID: safariBundleID)
        let firefoxUp = isRunning(bundleID: firefoxBundleID)
        guard chromeUp || safariUp || firefoxUp else {
            if detected != nil {
                clearIfNeeded(reason: "No browser running")
            } else if case .ended = presence {
                // Leave the ended line up until its timer returns to looking.
            } else {
                presence = .missed("Chrome, Safari, and Firefox aren't running")
            }
            return
        }
        polling = true
        readBrowserTabs(chrome: chromeUp, safari: safariUp, firefox: firefoxUp)
    }

    /// Chrome, Safari, and Firefox. The browser in front wins, so a Meet in
    /// Chrome is not hidden behind a Safari or Firefox tab left open from a test.
    private func readBrowserTabs(chrome: Bool, safari: Bool, firefox: Bool) {
        // A live recording already knows the room. Reading Firefox again now
        // stalls the transcript, the same way a busy accessibility walk did.
        let firefoxTabs = firefox
            ? (recordingIsActive() ? FirefoxTabs.cachedTabs() : FirefoxTabs.current())
            : []
        let group = DispatchGroup()
        let buckets = BrowserTabBuckets()
        let lock = NSLock()
        func collect(_ reader: BrowserTabsReader, _ name: String, _ running: Bool,
                     assign: @escaping @Sendable ([TabInfo]) -> Void) {
            guard running else { return }
            group.enter()
            reader.read { found, code, message in
                lock.lock()
                if let code {
                    buckets.failures.append((name, code, message))
                } else if let found {
                    assign(found)
                }
                lock.unlock()
                group.leave()
            }
        }
        collect(chromeReader, "Chrome", chrome) { buckets.chrome = $0 }
        collect(safariReader, "Safari", safari) { buckets.safari = $0 }
        group.notify(queue: .main) { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                let tabs = self.tabsForFrontBrowser(
                    chrome: buckets.chrome, safari: buckets.safari, firefox: firefoxTabs)
                // Chrome did not answer. An empty list would look like the room closed.
                if chrome, buckets.failures.contains(where: { $0.name == "Chrome" }),
                   let failure = buckets.failures.first(where: { $0.name == "Chrome" }) {
                    self.handle(tabs: nil, permissionCode: failure.code,
                                errorMessage: failure.message, browserName: failure.name,
                                leftPage: false)
                    return
                }
                if tabs.isEmpty, let failure = buckets.failures.first {
                    self.handle(tabs: nil, permissionCode: failure.code,
                                errorMessage: failure.message, browserName: failure.name,
                                leftPage: false)
                    return
                }
                let hasRoom = tabs.contains { MeetRoom.code(in: $0.url) != nil }
                if !hasRoom {
                    self.handle(tabs: tabs, permissionCode: nil, errorMessage: nil,
                                browserName: "browser", leftPage: false)
                    return
                }
                let follow = self.trackedCode ?? self.sessionCode
                let left = self.cachedLeftPage(for: follow)
                self.handle(tabs: tabs, permissionCode: nil, errorMessage: nil,
                            browserName: "browser", leftPage: left)
                let asked = self.trackedCode ?? self.sessionCode ?? follow
                self.startLeftCheckIfNeeded(tabs: tabs, code: asked)
            }
        }
    }

    /// A finished goodbye answer for this room. A question still out is skipped.
    private func cachedLeftPage(for code: String?) -> Bool {
        guard leftAnswerIsLeft else { return false }
        return leftAnswerCode == code
    }

    /// One goodbye read at a time. The poll does not wait. An answer for a room
    /// that is no longer open is thrown away.
    private func startLeftCheckIfNeeded(tabs: [TabInfo], code: String?) {
        guard !leftCheckRunning else { return }
        // A live recording still reads the page. Leaving often keeps a mute
        // button on screen, and that used to skip "You left the meeting".
        let readWhileLive = recordingIsActive()
        if !readWhileLive {
            switch MeetPageButton.latest() {
            case .present:
                // The mute read still sees the button. Don't ask Chrome again.
                if leftAnswerCode == code { leftAnswerIsLeft = false }
                return
            case .missing:
                break
            case nil:
                return
            }
        }
        leftCheckRunning = true
        let asked = code
        ChromeMeetLeftScript.shared.read(code: asked) { [weak self] answer in
            switch answer {
            case .left:
                Task { @MainActor in self?.finishLeftCheck(tabs: tabs, asked: asked, read: .left) }
            case .inCall:
                Task { @MainActor in self?.finishLeftCheck(tabs: tabs, asked: asked, read: .inCall) }
            case .missing:
                DispatchQueue.global(qos: .utility).async {
                    let left = MeetLeftPage.isShowing(tabs: tabs, code: asked)
                    let read: LeftRead = left ? .left : .unknown
                    Task { @MainActor in self?.finishLeftCheck(tabs: tabs, asked: asked, read: read) }
                }
            }
        }
    }

    private enum LeftRead { case left, inCall, unknown }

    /// A failed read does not change the last answer, so a live room is not ended.
    private func finishLeftCheck(tabs: [TabInfo], asked: String?, read: LeftRead) {
        leftCheckRunning = false
        let now = trackedCode ?? sessionCode
        guard asked == now else { return }
        switch read {
        case .unknown:
            return
        case .inCall:
            leftAnswerCode = asked
            leftAnswerIsLeft = false
        case .left:
            leftAnswerCode = asked
            leftAnswerIsLeft = true
            handle(tabs: tabs, permissionCode: nil, errorMessage: nil,
                   browserName: "browser", leftPage: true)
        }
    }

    /// Tabs from the front browser when that browser has a room. Otherwise every
    /// browser, so a Meet in a background window is still found.
    private func tabsForFrontBrowser(chrome: [TabInfo], safari: [TabInfo], firefox: [TabInfo]) -> [TabInfo] {
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let primary: [TabInfo]
        switch front {
        case chromeBundleID: primary = chrome
        case safariBundleID: primary = safari
        case firefoxBundleID: primary = firefox
        default: primary = []
        }
        if primary.contains(where: { MeetRoom.code(in: $0.url) != nil || ZoomRoom.code(in: $0.url) != nil }) {
            return primary
        }
        return chrome + safari + firefox
    }

    private func handle(tabs: [TabInfo]?, permissionCode: Int?, errorMessage: String?,
                        browserName: String, leftPage: Bool) {
        polling = false

        if let permissionCode {
            // -1743: user hasn't granted Automation permission for this browser.
            if permissionCode == -1743 {
                permissionHint = "Allow Thread to control \(browserName) in System Settings › Privacy & Security › Automation."
                presence = .needsChromePermission
            } else {
                permissionHint = nil
                let detail = errorMessage.map { " — \($0)" } ?? ""
                presence = .missed("\(browserName) didn't answer (\(permissionCode)\(detail))")
            }
            return
        }
        permissionHint = nil

        guard let tabs else {
            presence = .missed("Chrome returned no tab list")
            return
        }
        let roomTabs = tabs.filter { meetCode(in: $0.url) != nil }
        let zoomTabs = tabs.filter { ZoomRoom.code(in: $0.url) != nil }
        if let zoom = zoomTabs.first, roomTabs.isEmpty || trackedCode == ZoomRoom.code(in: zoom.url) {
            handleZoomChrome(zoom)
            return
        }
        if roomTabs.isEmpty, sessionCode != nil || trackedCode != nil || detected != nil {
            if missingSince == nil { missingSince = Date() }
            let gone = Date().timeIntervalSince(missingSince ?? Date())
            // Join now reloads the tab for a beat. Wait before calling it over.
            if gone < 1.5 {
                pacePoll()
                return
            }
            let title = detected?.title ?? "Google Meet"
            let code = sessionCode ?? detected?.code ?? trackedCode ?? "closed"
            if recordingIsActive(), code != "closed" {
                heldRecordingCode = code
            }
            detected = nil
            leftPageURL = nil
            sessionCode = nil
            missingSince = nil
            presence = .ended(title: title)
            dismissedCodes.remove(code)
            // A new key so Not Now on the End-button prompt does not swallow
            // the later "tab closed" prompt.
            offer(.ended, key: "closed-\(code)")
            trackedCode = nil
            pendingCode = nil
            scheduleReturnToLooking()
            pacePoll()
            return
        }
        missingSince = nil
        for tab in tabs {
            guard let code = meetCode(in: tab.url) else { continue }
            if dismissedURLs.contains(tab.url) || dismissedCodes.contains(code) {
                if trackedCode == nil { trackedCode = code }
                pacePoll()
                return
            }
            let inCall = isInCall(tabTitle: tab.title)
            let name = displayName(tabTitle: tab.title, code: code)
            let thisTabLeft = leftPage || MeetLeftPage.matches(tab.title)
            if thisTabLeft {
                offerEnd(title: name, code: code)
                noteLeftPage(url: tab.url, title: name)
                pacePoll()
                return
            }
            // Same room, and the page is not the goodbye screen. Lobby → joined
            // keeps this code. Drop a false End prompt instead of holding it.
            if leftPageURL != nil {
                leftPageURL = nil
                if notchPrompt == .ended {
                    notchPrompt = nil
                    clearEndPromptID &+= 1
                }
            }
            noteRoom(code: code, title: name)
            meetingIcon = "GoogleMeet"
            let meeting = DetectedMeeting(source: "Google Meet", title: name, code: code, url: tab.url, isInCall: inCall, icon: "GoogleMeet")
            if detected != meeting {
                detected = meeting
                endReset?.cancel()
                endReset = nil
                presence = inCall
                    ? .inCall(title: name, code: code)
                    : .lobby(title: name, code: code)
                #if DEBUG
                NSLog("[detector] %@: Google Meet \"%@\" (%@) %@",
                      inCall ? "in call" : "lobby", name, code, tab.url)
                #endif
            }
            pacePoll()
            return
        }
        if leftPageURL != nil {
            leftPageURL = nil
            scheduleReturnToLooking()
            return
        }
        if case .ended = presence { return }
        if let meet = tabs.first(where: { $0.url.localizedCaseInsensitiveContains("meet.google.com") }) {
            presence = .missed("Meet tab, no room code · \(Self.shortURL(meet.url))")
        } else {
            presence = .missed("Chrome open · \(tabs.count) tabs · no Meet room")
        }
    }

    private static func shortURL(_ url: String) -> String {
        if let range = url.range(of: "meet.google.com") {
            return String(url[range.lowerBound...].prefix(48))
        }
        return String(url.prefix(48))
    }

    /// Google Meet's pre-join/lobby screen keeps the generic "Google Meet" tab
    /// title; once you actually join it switches to "Meet - <name/code>". So a
    /// specific (non-generic) title means we're in the call.
    private func isInCall(tabTitle: String) -> Bool {
        let normalized = tabTitle.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return !normalized.isEmpty && normalized != "google meet"
    }

    /// Derives a human meeting name from the Meet tab title by stripping the
    /// "Meet" / "Google Meet" decorations and the bare room code.
    private func displayName(tabTitle: String, code: String) -> String {
        let separators = [" - ", " – ", " — ", " | "]
        var working = tabTitle
        for separator in separators {
            working = working.replacingOccurrences(of: separator, with: "\u{1}")
        }
        let parts = working
            .split(separator: "\u{1}")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { part in
                let lower = part.lowercased()
                return !lower.isEmpty && lower != "meet" && lower != "google meet" && part != code
            }
        let name = parts.joined(separator: " - ").trimmingCharacters(in: .whitespaces)
        // Ladder: real event name → bare room code → generic label.
        if !name.isEmpty { return name }
        return code.isEmpty ? "Google Meet" : code
    }

    private func clearIfNeeded(reason: String) {
        guard detected != nil else { return }
        let title = detected?.title ?? "Google Meet"
        #if DEBUG
        NSLog("[detector] cleared: %@", reason)
        #endif
        let code = detected?.code ?? trackedCode ?? ""
        detected = nil
        leftPageURL = nil
        presence = .ended(title: title)
        offerEnd(title: title, code: code)
        scheduleReturnToLooking()
    }

    /// First sight of a room, or a different room code in the same Chrome session.
    private func noteRoom(code: String, title: String) {
        if sessionCode == nil, let held = heldRecordingCode {
            if recordingIsActive() {
                sessionCode = held
            } else {
                heldRecordingCode = nil
            }
        }
        let previousSession = sessionCode
        if sessionCode == nil { sessionCode = code }
        if trackedCode == nil {
            let switching = previousSession != nil && previousSession != code
            if switching { endActiveRecording() }
            trackedCode = code
            if !suppressedDetect(code, switching: switching) {
                offer(.detected, key: "detected-\(code)")
            }
            if switching {
                sessionCode = code
                heldRecordingCode = code
            } else if previousSession == code, notchPrompt == .ended {
                // Same room came back after the gap. The note is still this call.
                notchPrompt = nil
                clearEndPromptID &+= 1
            }
        } else if trackedCode != code {
            trackedCode = code
            sessionCode = code
            leftPageURL = nil
            leftAnswerCode = nil
            leftAnswerIsLeft = false
            pendingCode = nil
            endActiveRecording()
            if !suppressedDetect(code, switching: true) {
                offer(.detected, key: "detected-\(code)")
            }
            heldRecordingCode = code
        }
        _ = title
    }

    /// The room was already declined, or a recording is already going. Opening
    /// the note window and coming back to the notch is not a new meeting.
    private func suppressedDetect(_ code: String, switching: Bool) -> Bool {
        if dismissedCodes.contains(code) { return true }
        if recordingIsActive(), !switching { return true }
        return false
    }

    /// How long after the calendar start we still call it Meeting Starting.
    /// A meeting already underway does not qualify, so a room you open still
    /// gets Meeting Detected.
    private let startingWindow: TimeInterval = 90

    /// A video call whose start time is now, not one already in progress.
    private func startingCall() -> StartingMeeting? {
        let now = Date()
        return inProgressCall().flatMap { event in
            let sinceStart = now.timeIntervalSince(event.start)
            return sinceStart >= 0 && sinceStart <= startingWindow ? event : nil
        }
    }

    /// A calendar call that is underway and has a video link.
    private func inProgressCall() -> StartingMeeting? {
        let calendar = AppleCalendarController.shared
        guard calendar.isConnected else { return nil }
        let now = Date()
        guard let event = calendar.events.first(where: { item in
            !item.allDay && item.join != nil && item.start <= now && now < item.end
        }) else { return nil }
        let detail = String(event.notes.characters)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return StartingMeeting(
            id: event.id,
            title: event.title,
            detail: detail,
            start: event.start,
            end: event.end,
            people: event.participants,
            joinURL: event.join?.url,
            icon: event.join?.icon ?? "GoogleMeet"
        )
    }

    /// Meeting Starting replaces Meeting Detected only for a call that just began.
    /// Anything else, including a meeting already underway, stays a normal detection.
    @discardableResult
    private func considerStarting() -> Bool {
        guard let event = startingCall() else { return false }
        if acceptedStarting.contains(event.id) || dismissedStarting.contains(event.id) {
            return false
        }
        if offeredStartingID == event.id { return true }
        presentStarting(event)
        return true
    }

    private func presentStarting(_ event: StartingMeeting) {
        startingMeeting = event
        meetingIcon = event.icon
        offeredStartingID = event.id
        offeredKey = "starting-\(event.id)"
        notchPrompt = .starting
        notchPromptID &+= 1
        onNotchPrompt(.starting)
    }

    private func offerEnd(title: String, code: String) {
        guard trackedCode != nil || !code.isEmpty else { return }
        offer(.ended, key: "ended-\(code)")
        trackedCode = nil
        pendingCode = nil
        _ = title
    }

    private func offer(_ prompt: MeetingNotchPrompt, key: String) {
        guard offeredKey != key else { return }
        if prompt == .detected, let until = quietDetectUntil, until > Date() {
            offeredKey = key
            quietDetectUntil = nil
            return
        }
        offeredKey = key
        notchPrompt = prompt
        notchPromptID &+= 1
        onNotchPrompt(prompt)
        // The End button is read from the Meet page. Ask once, when a room
        // first appears, so that later check is allowed to run.
        if prompt == .detected, !AXIsProcessTrusted() {
            let options = [
                kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true
            ] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
    }

    /// The End button leaves the room link in place and shows "You left the
    /// meeting". Hold that ended state until the link goes away or they rejoin.
    private func noteLeftPage(url: String, title: String) {
        let changed = detected != nil || leftPageURL != url
        detected = nil
        leftPageURL = url
        endReset?.cancel()
        endReset = nil
        presence = .ended(title: title)
        if changed {
            #if DEBUG
            NSLog("[detector] left page: %@", title)
            #endif
        }
    }

    /// Slow while nothing is in a call. Fast once a room is open, so End is not late.
    private func pacePoll() {
        let live = trackedCode != nil || leftPageURL != nil
        let want = live ? livePollInterval : idlePollInterval
        guard abs(pollInterval - want) > 0.05 else { return }
        pollInterval = want
        scheduleTimer()
    }

    private func scheduleTimer() {
        pollTimer?.invalidate()
        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func scheduleReturnToLooking() {
        endReset?.cancel()
        endReset = Task { @MainActor in
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled else { return }
            if case .ended = self.presence { self.presence = .looking }
        }
    }

    private func isRunning(bundleID: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleID }
    }

    private func meetCode(in url: String) -> String? {
        MeetRoom.code(in: url)
    }

    /// The Zoom app's meeting window is open. Same prompt as a Meet room.
    private func handleZoomDesktop(_ meeting: ZoomDesktopMeeting.Room) {
        if zoomDesktopCode == nil {
            zoomDesktopCode = "zoom-desktop-\(Int(Date().timeIntervalSince1970))"
        }
        let code = zoomDesktopCode ?? "zoom-desktop"
        guard !dismissedCodes.contains(code) else {
            if trackedCode == nil { trackedCode = code }
            pacePoll()
            return
        }
        meetingIcon = "Zoom"
        let found = DetectedMeeting(source: "Zoom", title: meeting.title, code: code,
                                    url: "zoom-desktop://\(code)", isInCall: true, icon: "Zoom")
        if detected != found {
            detected = found
            endReset?.cancel()
            endReset = nil
            presence = .inCall(title: meeting.title, code: code)
        }
        noteRoom(code: code, title: meeting.title)
        missingSince = nil
        pacePoll()
    }

    /// The Teams app is in a call. Leave plus mute is the meeting; closing that
    /// window ends it.
    private func handleTeamsDesktop(_ meeting: TeamsDesktopMeeting.Room) {
        if teamsDesktopCode == nil {
            teamsDesktopCode = "teams-desktop-\(Int(Date().timeIntervalSince1970))"
        }
        let code = teamsDesktopCode ?? "teams-desktop"
        guard !dismissedCodes.contains(code) else {
            if trackedCode == nil { trackedCode = code }
            pacePoll()
            return
        }
        meetingIcon = "Teams"
        let found = DetectedMeeting(source: "Microsoft Teams", title: meeting.title, code: code,
                                    url: "teams-desktop://\(code)", isInCall: true, icon: "Teams")
        if detected != found {
            detected = found
            endReset?.cancel()
            endReset = nil
            presence = .inCall(title: meeting.title, code: code)
        }
        noteRoom(code: code, title: meeting.title)
        missingSince = nil
        pacePoll()
    }

    /// Leave and mute are read off the click thread. A failed look does not end the call.
    private func startTeamsChromeLookIfNeeded() {
        guard !teamsLookRunning else { return }
        guard isRunning(bundleID: chromeBundleID) else { return }
        if teamsChromeCode == nil, trackedCode != nil { return }
        teamsLookRunning = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let look = TeamsChromeMeeting.look()
            Task { @MainActor in
                guard let self else { return }
                self.teamsLookRunning = false
                self.teamsLook = look
                guard case .notInCall = look, let code = self.teamsChromeCode else { return }
                self.teamsChromeCode = nil
                self.finish(title: self.detected?.title ?? "Microsoft Teams", code: code)
            }
        }
    }

    /// The web client tab is still open. Leave and mute gone means the call ended.
    private func startZoomChromeLookIfNeeded(code: String, title: String, url: String) {
        guard !zoomLookRunning else { return }
        zoomLookRunning = true
        let asked = code
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let look = ZoomWebCall.look()
            Task { @MainActor in
                guard let self else { return }
                self.zoomLookRunning = false
                guard case .notInCall = look else { return }
                let now = self.trackedCode ?? self.sessionCode
                guard now == asked else { return }
                self.offerEnd(title: title, code: asked)
                self.noteLeftPage(url: url, title: title)
            }
        }
    }

    /// A Teams call in Chrome. Leave and the mic button mean the meeting is open.
    private func handleTeamsChromeCall(_ meeting: TeamsChromeMeeting.Room) {
        if teamsChromeCode == nil {
            teamsChromeCode = "teams-chrome-\(Int(Date().timeIntervalSince1970))"
        }
        let code = teamsChromeCode ?? "teams-chrome"
        guard !dismissedCodes.contains(code) else {
            if trackedCode == nil { trackedCode = code }
            pacePoll()
            return
        }
        meetingIcon = "Teams"
        let found = DetectedMeeting(source: "Microsoft Teams", title: meeting.title, code: code,
                                    url: "teams-chrome://\(code)", isInCall: true, icon: "Teams")
        if detected != found {
            detected = found
            endReset?.cancel()
            endReset = nil
            presence = .inCall(title: meeting.title, code: code)
        }
        noteRoom(code: code, title: meeting.title)
        missingSince = nil
        pacePoll()
    }

    /// A Zoom meeting open in Chrome. The join link before the web client does
    /// not count. Closing that tab ends it.
    private func handleZoomChrome(_ tab: TabInfo) {
        guard let code = ZoomRoom.code(in: tab.url) else { return }
        if dismissedURLs.contains(tab.url) || dismissedCodes.contains(code) {
            if trackedCode == nil { trackedCode = code }
            pacePoll()
            return
        }
        let title = zoomTitle(tab.title)
        if MeetLeftPage.matches(tab.title) {
            offerEnd(title: title, code: code)
            noteLeftPage(url: tab.url, title: title)
            pacePoll()
            return
        }
        meetingIcon = "Zoom"
        noteRoom(code: code, title: title)
        startZoomChromeLookIfNeeded(code: code, title: title, url: tab.url)
        let meeting = DetectedMeeting(source: "Zoom", title: title, code: code, url: tab.url,
                                      isInCall: true, icon: "Zoom")
        if detected != meeting {
            detected = meeting
            endReset?.cancel()
            endReset = nil
            presence = .inCall(title: title, code: code)
        }
        missingSince = nil
        pacePoll()
    }

    private func zoomTitle(_ tabTitle: String) -> String {
        let trimmed = tabTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty || lower == "zoom" || lower == "zoom meeting" || lower.hasPrefix("join ") {
            return "Zoom"
        }
        return trimmed
    }

    private func finish(title: String, code: String) {
        detected = nil
        leftPageURL = nil
        sessionCode = nil
        missingSince = nil
        presence = .ended(title: title)
        dismissedCodes.remove(code)
        offer(.ended, key: "closed-\(code)")
        trackedCode = nil
        pendingCode = nil
        scheduleReturnToLooking()
        pacePoll()
    }
}

/// A Teams call in Chrome. The tab stays on teams.microsoft.com, so the call
/// itself is the Leave button together with Mute or Unmute mic.
enum TeamsChromeMeeting {
    struct Room {
        var title: String
    }

    enum Look { case inCall(Room), notInCall, unavailable }

    /// Finished look. Chrome not answering is unavailable, not "the call ended".
    static func look() -> Look {
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome").first else { return .unavailable }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return .unavailable }
        var sawTeamsPage = false
        for window in windows {
            switch hit(in: window) {
            case .call(let title):
                return .inCall(Room(title: title))
            case .page:
                sawTeamsPage = true
            case .none:
                break
            }
        }
        return sawTeamsPage ? .notInCall : .unavailable
    }

    private enum Hit { case call(String), page, none }

    static func current() -> Room? {
        if case .inCall(let room) = look() { return room }
        return nil
    }

    private static func hit(in root: AXUIElement) -> Hit {
        var sawTeams = false
        var sawLeave = false
        var sawMic = false
        var title = ""
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 4_000 {
            let (element, depth) = queue[index]
            index += 1
            var roleRef: CFTypeRef?
            let role = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success
                ? (roleRef as? String ?? "") : ""
            func text(_ attribute: String) -> String {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                      let string = value as? String else { return "" }
                return string
            }
            let blob = [text("AXURL"), text(kAXTitleAttribute as String),
                        text(kAXDescriptionAttribute as String)]
                .joined(separator: " ").lowercased()
            if role == "AXWebArea" || role == "AXWindow" {
                if blob.contains("teams.microsoft") || blob.contains("teams.live")
                    || blob.contains("microsoft teams") {
                    sawTeams = true
                    let raw = text(kAXTitleAttribute as String)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !raw.isEmpty, raw.lowercased() != "microsoft teams" {
                        title = raw
                    }
                }
            }
            if role == "AXButton" {
                if blob.contains("leave") { sawLeave = true }
                if blob.contains("unmute") || blob.contains("mute mic") || blob.contains("mute microphone") {
                    sawMic = true
                }
            }
            if sawTeams && sawLeave && sawMic {
                let cleaned = title.replacingOccurrences(of: "| Microsoft Teams", with: "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                return .call(cleaned.isEmpty ? "Microsoft Teams" : cleaned)
            }
            guard depth < 24 else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children { queue.append((child, depth + 1)) }
            }
        }
        return sawTeams ? .page : .none
    }
}

/// A call in the Microsoft Teams app. Leave plus the mute control means a meeting is open.
enum TeamsDesktopMeeting {
    struct Room {
        var title: String
    }

    static func current() -> Room? {
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.microsoft.teams2").first else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }
        for window in windows where isMeeting(window) {
            var title = ""
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
               let text = titleRef as? String {
                title = text.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            let generic = title.isEmpty
                || title.lowercased() == "microsoft teams"
                || title.lowercased() == "teams"
            return Room(title: generic ? "Microsoft Teams" : title)
        }
        return nil
    }

    private static func isMeeting(_ root: AXUIElement) -> Bool {
        var foundLeave = false
        var foundMute = false
        var queue: [AXUIElement] = [root]
        var index = 0
        while index < queue.count, index < 3_000 {
            let element = queue[index]
            index += 1
            var roleRef: CFTypeRef?
            var descriptionRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success,
               (roleRef as? String) == "AXButton",
               AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descriptionRef) == .success,
               let description = (descriptionRef as? String)?.lowercased() {
                if description == "leave" || description.hasPrefix("leave (")
                    || description == "hang up" || description == "end call" {
                    foundLeave = true
                }
                if description == "mute" || description == "unmute"
                    || description.hasPrefix("mute ") || description.hasPrefix("unmute ") {
                    foundMute = true
                }
            }
            if foundLeave && foundMute { return true }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return false
    }
}

/// A Zoom meeting running in the Zoom app, seen from its participant tiles.
enum ZoomDesktopMeeting {
    struct Room {
        var title: String
    }

    static func current() -> Room? {
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: "us.zoom.xos").first else { return nil }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return nil }
        for window in windows {
            var title = ""
            var titleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success,
               let text = titleRef as? String {
                title = text
            }
            if containsParticipant(window) {
                let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
                let name = (trimmed.isEmpty || trimmed == "Zoom Meeting") ? "Zoom" : trimmed
                return Room(title: name)
            }
        }
        return nil
    }

    private static func containsParticipant(_ root: AXUIElement) -> Bool {
        var queue: [AXUIElement] = [root]
        var index = 0
        while index < queue.count, index < 2_500 {
            let element = queue[index]
            index += 1
            var descriptionRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXDescriptionAttribute as CFString, &descriptionRef) == .success,
               let description = descriptionRef as? String,
               description.contains("Computer audio") {
                return true
            }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                queue.append(contentsOf: children)
            }
        }
        return false
    }
}

/// A Zoom call in Chrome. Leave and the mic button mean the meeting is still open.
enum ZoomWebCall {
    enum Look { case inCall, notInCall, unavailable }

    static func look() -> Look {
        guard let app = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome").first else { return .unavailable }
        let element = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetAttributeValue(element, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement] else { return .unavailable }
        var sawClient = false
        for window in windows {
            switch classify(window) {
            case .inCall: return .inCall
            case .client: sawClient = true
            case .other: break
            }
        }
        return sawClient ? .notInCall : .unavailable
    }

    private enum Hit { case inCall, client, other }

    private static func classify(_ root: AXUIElement) -> Hit {
        var sawZoom = false
        var sawLeave = false
        var sawMic = false
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 4_000 {
            let (element, depth) = queue[index]
            index += 1
            var roleRef: CFTypeRef?
            let role = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef) == .success
                ? (roleRef as? String ?? "") : ""
            func text(_ attribute: String) -> String {
                var value: CFTypeRef?
                guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
                      let string = value as? String else { return "" }
                return string.lowercased()
            }
            let blob = [text("AXURL"), text(kAXTitleAttribute as String), text(kAXDescriptionAttribute as String)]
                .joined(separator: " ")
            if blob.contains("zoom.us/wc/") { sawZoom = true }
            if role == "AXButton" {
                if blob.contains("leave") { sawLeave = true }
                if blob.contains("mute") || blob.contains("unmute") { sawMic = true }
            }
            if sawZoom && sawLeave && sawMic { return .inCall }
            guard depth < 24 else { continue }
            var childrenRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &childrenRef) == .success,
               let children = childrenRef as? [AXUIElement] {
                for child in children { queue.append((child, depth + 1)) }
            }
        }
        return sawZoom ? .client : .other
    }
}

/// The Zoom web client room, `zoom.us/wc/<id>`. The plain join link does not count.
enum ZoomRoom {
    private static let regex = try! NSRegularExpression(
        pattern: #"zoom\.us/wc/(\d{9,13})"#,
        options: [.caseInsensitive]
    )

    static func code(in url: String) -> String? {
        let range = NSRange(url.startIndex..., in: url)
        guard let match = regex.firstMatch(in: url, range: range),
              let codeRange = Range(match.range(at: 1), in: url) else { return nil }
        return "zoom-\(url[codeRange])"
    }
}

/// A room code is three groups of letters, directly on the domain or under /meet/.
enum MeetRoom {
    private static let regex = try! NSRegularExpression(
        pattern: #"meet\.google\.com/(?:meet/)?([a-z]{3}-[a-z]{4}-[a-z]{3})"#,
        options: [.caseInsensitive]
    )

    static func code(in url: String) -> String? {
        let range = NSRange(url.startIndex..., in: url)
        guard let match = regex.firstMatch(in: url, range: range),
              let codeRange = Range(match.range(at: 1), in: url) else { return nil }
        return String(url[codeRange])
    }
}

/// Front Meet tab only. A live call still has the mute button, so the page is not read.
private final class ChromeMeetLeftScript: @unchecked Sendable {
    enum Answer { case left, inCall, missing }

    static let shared = ChromeMeetLeftScript()

    /// The mute read already found the button gone. This only reads the short page.
    private static let javaScript =
        "(function(){var t=(document.body&&document.body.innerText||'').slice(0,500).toLowerCase();" +
        "if(t.indexOf('you left the meeting')!==-1||t.indexOf('return to home screen')!==-1)return 'left';" +
        "return 'in';})()"

    private var script: NSAppleScript?
    private var compiledFor: String?
    private let queue = DispatchQueue(label: "com.thread.meet-left")

    func read(code: String?, completion: @escaping @Sendable (Answer) -> Void) {
        queue.async { [self] in
            let key = code ?? ""
            if script == nil || compiledFor != key {
                let roomCheck = key.isEmpty ? "" : "if u does not contain \"\(key)\" then return \"missing\""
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
                    \(roomCheck)
                    try
                        return execute t javascript "\(Self.javaScript)"
                    on error
                        return "missing"
                    end try
                end tell
                """)
                compiledFor = key
            }
            var errorInfo: NSDictionary?
            let result = script?.executeAndReturnError(&errorInfo)
            if errorInfo != nil {
                completion(.missing)
                return
            }
            switch result?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            case "left": completion(.left)
            case "in": completion(.inCall)
            default: completion(.missing)
            }
        }
    }
}

/// Looks for Meet's goodbye heading. Runs only when a room tab is already open,
/// stops at the first match, and gives up quickly so an ordinary poll stays cheap.
enum MeetLeftPage {
    private static let phrases = ["you left the meeting", "return to home screen"]

    static func matches(_ text: String) -> Bool {
        let lower = text.lowercased()
        return phrases.contains { lower.contains($0) }
    }

    /// Searches only the Meet page, not Chrome's toolbar. Runs off the main
    /// thread. Gives up if Accessibility isn't allowed; the tab list still
    /// ends the meeting when the room link is gone.
    static func isShowing(tabs: [TabInfo]?, code: String?) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        guard let tabs else { return false }
        let roomTabs = tabs.filter { tab in
            guard let found = MeetRoom.code(in: tab.url) else { return false }
            return code == nil || found == code
        }
        guard !roomTabs.isEmpty else { return false }
        if roomTabs.contains(where: { matches($0.title) }) { return true }
        guard let chrome = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome").first else { return false }

        let app = AXUIElementCreateApplication(chrome.processIdentifier)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let started = Date()
        var seen = 0
        let areas = webAreas(app, code: code, seen: &seen, started: started)
        // Fresh budget. The walk above may have used its own time finding the page.
        let pageStarted = Date()
        var pageSeen = 0
        for area in areas {
            if containsPhrase(area, depth: 0, seen: &pageSeen, started: pageStarted) { return true }
        }
        return false
    }

    /// Finds Meet's page area. Stops descending once a web area is found so
    /// Chrome's bookmarks and toolbar don't eat the time budget.
    private static func webAreas(_ root: AXUIElement, code: String?, seen: inout Int, started: Date) -> [AXUIElement] {
        var matchedCode: [AXUIElement] = []
        var anyMeet: [AXUIElement] = []
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, seen < 2_500, Date().timeIntervalSince(started) < 0.08 {
            let (element, depth) = queue[index]
            index += 1
            seen += 1
            if string(element, kAXRoleAttribute as String) == "AXWebArea" {
                let url = string(element, "AXURL").lowercased()
                let title = string(element, kAXTitleAttribute as String).lowercased()
                let isMeet = url.contains("meet.google.com") || matches(title)
                if isMeet {
                    anyMeet.append(element)
                    if let code, url.contains(code.lowercased()) {
                        matchedCode.append(element)
                    }
                }
                continue
            }
            guard depth < 25 else { continue }
            for child in children(element, kAXChildrenAttribute as String) {
                queue.append((child, depth + 1))
            }
        }
        if !matchedCode.isEmpty { return matchedCode }
        // No URL on the page area: only trust it when there is a single Meet page,
        // so a leftover "You left" tab cannot end the room you just joined.
        return anyMeet.count == 1 ? anyMeet : []
    }

    private static func containsPhrase(_ element: AXUIElement, depth: Int,
                                       seen: inout Int, started: Date) -> Bool {
        if depth > 24 || seen >= 800 || Date().timeIntervalSince(started) > 0.04 {
            return false
        }
        seen += 1
        for attribute in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            if matches(string(element, attribute as String)) { return true }
        }
        for child in children(element, kAXChildrenAttribute as String) {
            if containsPhrase(child, depth: depth + 1, seen: &seen, started: started) { return true }
        }
        return false
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let text = value as? String else { return "" }
        return text
    }

    private static func children(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let items = value as? [AXUIElement] else { return [] }
        return items
    }
}
