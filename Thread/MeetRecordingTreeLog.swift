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
import Foundation

/// While a recording is running, writes who Meet marks as speaking.
/// A name counts only when it sits inside a group carrying `kssMZb`.
/// The file is replaced at the start of each recording.
///
/// Output: ~/meet-tree-log.txt
final class MeetRecordingTreeLog {
    static let shared = MeetRecordingTreeLog()

    private let queue = DispatchQueue(label: "com.thread.meet-tree-log", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var started: Date?
    private var lastSpoken: String?
    private var samples: [(time: Date, name: String?)] = []
    private let sampleLock = NSLock()
    private let output = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("meet-tree-log.txt")

    private init() {}

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.started = Date()
            self.lastSpoken = nil
            self.sampleLock.lock()
            self.samples.removeAll()
            self.sampleLock.unlock()
            self.write("=== recording started \(Self.stamp()) ===\n", append: false)
            self.write("Names are read only from the tile Meet marks as speaking.\n")
            self.capture(force: true)
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
            timer.setEventHandler { [weak self] in self?.capture(force: false) }
            self.timer = timer
            timer.resume()
        }
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.timer?.cancel()
            self.timer = nil
            self.capture(force: false)
            self.write("[\(self.clock())] recording stopped\n")
            self.started = nil
        }
    }

    private func capture(force: Bool) {
        guard let names = Self.speakingNames() else {
            if force {
                let titles = Self.windowTitles().joined(separator: " | ")
                write("[\(clock())] no Google Meet page in Chrome\n")
                if !titles.isEmpty { write("  windows: \(titles)\n") }
            }
            return
        }
        // One name can label a line. Two names at once means the tiles overlap.
        let spoken: String? = names.count == 1 ? names[0] : nil
        remember(spoken)
        let label = spoken ?? "nobody"
        if !force, label == lastSpoken { return }
        lastSpoken = label
        write("[\(clock())] speaking: \(label)\n")
    }

    /// The remote name in effect for most of a transcript turn. Your own name
    /// is ignored, because those lines already come from the microphone.
    func remoteName(from start: Date, to end: Date, excluding: String?) -> String? {
        sampleLock.lock()
        let window = samples.filter {
            $0.time >= start.addingTimeInterval(-0.5) && $0.time <= end.addingTimeInterval(0.4)
        }
        sampleLock.unlock()
        var counts: [String: Int] = [:]
        for sample in window {
            guard let name = sample.name, name != excluding else { continue }
            counts[name, default: 0] += 1
        }
        return counts.max(by: { $0.value < $1.value })?.key
    }

    func currentRemoteName(excluding: String?) -> String? {
        sampleLock.lock()
        let name = samples.last?.name
        sampleLock.unlock()
        guard let name, name != excluding else { return nil }
        return name
    }

    private func remember(_ name: String?) {
        sampleLock.lock()
        samples.append((Date(), name))
        if samples.count > 600 { samples.removeFirst(samples.count - 600) }
        sampleLock.unlock()
    }

    private func clock() -> String {
        let seconds = Int(Date().timeIntervalSince(started ?? Date()))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func write(_ text: String, append: Bool = true) {
        let data = Data(text.utf8)
        if append, FileManager.default.fileExists(atPath: output.path),
           let handle = try? FileHandle(forWritingTo: output) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: output)
        }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }

    /// Names found inside groups Meet has marked with `kssMZb`. Nil when the
    /// Meet page itself cannot be found.
    private static func speakingNames() -> [String]? {
        guard AXIsProcessTrusted() else { return ["accessibility not allowed"] }
        guard let chrome = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome").first else {
            return nil
        }
        let app = AXUIElementCreateApplication(chrome.processIdentifier)
        AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        guard let area = meetArea(app) else { return nil }
        var names = Set<String>()
        var queue: [(AXUIElement, Int)] = [(area, 0)]
        var index = 0
        while index < queue.count, index < 4_000 {
            let (element, depth) = queue[index]
            index += 1
            if string(element, "AXDOMClassList").contains("kssMZb") {
                names.formUnion(personNames(inside: element))
            }
            guard depth < 28 else { continue }
            for child in children(element) {
                queue.append((child, depth + 1))
            }
        }
        return Array(names)
    }

    /// Static text under a speaking group that looks like a person's name.
    private static func personNames(inside root: AXUIElement) -> Set<String> {
        var found = Set<String>()
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 200 {
            let (element, depth) = queue[index]
            index += 1
            if string(element, kAXRoleAttribute as String) == "AXStaticText" {
                let text = [
                    string(element, kAXValueAttribute as String),
                    string(element, kAXTitleAttribute as String),
                    string(element, kAXDescriptionAttribute as String),
                ].first { !$0.isEmpty } ?? ""
                if let name = personName(text) { found.insert(name) }
            }
            guard depth < 8 else { continue }
            for child in children(element) {
                queue.append((child, depth + 1))
            }
        }
        return found
    }

    private static func personName(_ raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let room = roomLabel(text) { return room }
        let words = text.split(separator: " ").map(String.init)
        guard (1...3).contains(words.count) else { return nil }
        guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
        let lower = text.lowercased()
        let blocked = [
            "microphone", "camera", "background", "reframe", "share", "leave",
            "chat", "reaction", "caption", "settings", "gemini", "meeting",
            "joined", "options", "hand", "mute", "effects", "presenting",
        ]
        if blocked.contains(where: { lower.contains($0) }) { return nil }
        return text
    }

    /// A conference room on the outlined tile, such as "Boston (19, C11)".
    /// A person-name rule drops this because of the number.
    private static func roomLabel(_ text: String) -> String? {
        let words = text.split(separator: " ").map(String.init)
        guard (1...6).contains(words.count), text.count <= 40 else { return nil }
        guard text.rangeOfCharacter(from: .decimalDigits) != nil else { return nil }
        guard text.rangeOfCharacter(from: .letters) != nil else { return nil }
        let lower = text.lowercased()
        let blocked = [
            "microphone", "camera", "caption", "settings", "gemini", "meeting",
            "mute", "participants",
        ]
        if blocked.contains(where: { lower.contains($0) }) { return nil }
        let named = words.contains { word in
            guard let first = word.first, first.isLetter, word.count >= 2 else { return false }
            let lower = word.lowercased()
            return lower != "am" && lower != "pm"
        }
        guard named else { return nil }
        return text
    }

    /// The Meet tab is identified by its window title. The page node often has
    /// no address, which is why a URL-only search reported no page.
    private static func meetArea(_ root: AXUIElement) -> AXUIElement? {
        var byURL: AXUIElement?
        var byTitle: AXUIElement?
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 2_500 {
            let (element, depth) = queue[index]
            index += 1
            let role = string(element, kAXRoleAttribute as String)
            if role == "AXWindow" || role == "AXWebArea" {
                let blob = (
                    string(element, kAXTitleAttribute as String) + " "
                    + string(element, "AXURL")
                ).lowercased()
                if blob.contains("meet.google.com"), role == "AXWebArea" { return element }
                if blob.contains("meet.google.com") { byURL = element }
                if blob.contains("meet") { byTitle = element }
            }
            if role == "AXWebArea", byURL != nil || (byTitle != nil && depth > 0) {
                let url = string(element, "AXURL").lowercased()
                let title = string(element, kAXTitleAttribute as String).lowercased()
                if url.contains("meet.google.com") { return element }
                if byTitle != nil, title.isEmpty || title.contains("meet") { return element }
            }
            guard depth < 25 else { continue }
            for child in children(element) {
                queue.append((child, depth + 1))
            }
        }
        if let window = byURL ?? byTitle {
            return firstWebArea(window) ?? window
        }
        return nil
    }

    private static func firstWebArea(_ root: AXUIElement) -> AXUIElement? {
        if string(root, kAXRoleAttribute as String) == "AXWebArea" { return root }
        var queue: [(AXUIElement, Int)] = [(root, 0)]
        var index = 0
        while index < queue.count, index < 800 {
            let (element, depth) = queue[index]
            index += 1
            if string(element, kAXRoleAttribute as String) == "AXWebArea" { return element }
            guard depth < 12 else { continue }
            for child in children(element) { queue.append((child, depth + 1)) }
        }
        return nil
    }

    private static func windowTitles() -> [String] {
        guard let chrome = NSRunningApplication
            .runningApplications(withBundleIdentifier: "com.google.Chrome").first else {
            return ["Chrome not running"]
        }
        let app = AXUIElementCreateApplication(chrome.processIdentifier)
        return children(app).compactMap { window in
            let title = string(window, kAXTitleAttribute as String)
            return title.isEmpty ? nil : title
        }
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value else { return "" }
        if let text = value as? String { return text }
        if let list = value as? [String] { return list.joined(separator: " ") }
        if let list = value as? [Any] {
            return list.compactMap { $0 as? String }.joined(separator: " ")
        }
        return ""
    }

    private static func children(_ element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success,
              let items = value as? [AXUIElement] else { return [] }
        return items
    }
}
