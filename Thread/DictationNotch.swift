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
import SwiftUI
import AppKit
import ApplicationServices
import AVFoundation
import Carbon
import Speech
import ScreenCaptureKit

/// Dictation. Option-Space starts and stops it. The notch shows the transcript,
/// then the cleaned line, and that line is pasted at the cursor.

/// The last few finished dictation lines. Newest first. Empty stops are not kept.
@MainActor
final class DictationHistory: ObservableObject {
    static let shared = DictationHistory()
    static let steps = [0, 5, 10, 50]

    struct Item: Identifiable, Codable, Equatable {
        var id: UUID
        var text: String
        var createdAt: Date
    }

    @Published private(set) var items: [Item] = []
    private let key = "dictation.recent"

    static var limit: Int {
        let raw = UserDefaults.standard.object(forKey: AppSettings.dictationKeepKey) as? Int ?? 5
        return steps.contains(raw) ? raw : 5
    }

    private init() {
        guard let data = UserDefaults.standard.data(forKey: key),
              let saved = try? JSONDecoder().decode([Item].self, from: data) else { return }
        items = Array(saved.prefix(Self.limit))
    }

    func add(_ text: String) {
        guard Self.limit > 0 else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        items.insert(Item(id: UUID(), text: trimmed, createdAt: Date()), at: 0)
        trim(to: Self.limit)
    }

    /// Drops the oldest lines when Settings lowers the count. A higher count only makes room.
    func apply(limit: Int) {
        let next = Self.steps.contains(limit) ? limit : 5
        UserDefaults.standard.set(next, forKey: AppSettings.dictationKeepKey)
        trim(to: next)
    }

    func remove(_ id: UUID) {
        items.removeAll { $0.id == id }
        persist()
    }

    private func trim(to limit: Int) {
        if items.count > limit { items = Array(items.prefix(limit)) }
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }
}

/// The key the user chose in Settings. One press starts, the next press stops.
struct DictationShortcut: Equatable {
    var keyCode: UInt16
    var modifiers: NSEvent.ModifierFlags
    var label: String

    static let storageKey = "dictation.shortcut"
    /// No letter or space. The shortcut is the modifiers themselves, such as Fn.
    static let modifierOnly: UInt16 = .max
    static let trackedModifiers: NSEvent.ModifierFlags = [.command, .option, .control, .shift, .function]
    /// Option-Space until they pick their own.
    static let fallback = DictationShortcut(keyCode: 49, modifiers: .option, label: "Space")

    var isModifierOnly: Bool { keyCode == Self.modifierOnly }

    static var current: DictationShortcut {
        guard let raw = UserDefaults.standard.string(forKey: storageKey) else { return fallback }
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 3,
              let code = UInt16(parts[0]),
              let mods = UInt(parts[1])
        else { return fallback }
        let label = String(parts[2])
        return DictationShortcut(
            keyCode: code,
            modifiers: NSEvent.ModifierFlags(rawValue: mods).intersection(trackedModifiers),
            label: label.isEmpty ? "Key" : label
        )
    }

    func save() {
        let mods = modifiers.intersection(Self.trackedModifiers).rawValue
        UserDefaults.standard.set("\(keyCode):\(mods):\(label)", forKey: Self.storageKey)
    }

    var display: String {
        var marks = ""
        if modifiers.contains(.control) { marks += "⌃" }
        if modifiers.contains(.option) { marks += "⌥" }
        if modifiers.contains(.shift) { marks += "⇧" }
        if modifiers.contains(.command) { marks += "⌘" }
        if modifiers.contains(.function) { marks += "fn" }
        if isModifierOnly { return marks.isEmpty ? "Key" : marks }
        return marks + label
    }

    func matches(keyCode: UInt16, flags: CGEventFlags) -> Bool {
        guard keyCode == self.keyCode else { return false }
        let wanted = self.modifiers
        func has(_ flag: CGEventFlags.Element, _ modifier: NSEvent.ModifierFlags) -> Bool {
            flags.contains(flag) == wanted.contains(modifier)
        }
        return has(.maskCommand, .command)
            && has(.maskAlternate, .option)
            && has(.maskControl, .control)
            && has(.maskShift, .shift)
    }
}

/// Turns "James is spelled J-A-Y-M-E-S" into Jaymes and drops the spelling phrase.
private enum SpellingCommand {
    struct Hit {
        var spoken: String
        var spelled: String
    }

    static func apply(_ text: String, allowOpenEnding: Bool) -> (text: String, learned: [Hit]) {
        var result = applyCase(normalizeDashes(text))
        let named = applyIsA(result)
        result = named.text
        var learned = named.learned
        let pattern = #"\b([A-Za-z][A-Za-z']*)\s+(?:is\s+)?spel(?:led|t)\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return (text, [])
        }
        var location = 0
        var guardrail = 0
        while guardrail < 8 {
            guardrail += 1
            let ns = result as NSString
            guard location < ns.length else { break }
            let search = NSRange(location: location, length: ns.length - location)
            guard let match = regex.firstMatch(in: result, range: search),
                  let wordRange = Range(match.range(at: 1), in: result),
                  let clause = Range(match.range, in: result)
            else { break }
            let spoken = String(result[wordRange])
            let after = String(result[clause.upperBound...])
            guard let letters = readSpelling(after, allowOpenEnding: allowOpenEnding) else {
                location = match.range.location + match.range.length
                continue
            }
            let spelled = styled(letters.letters)
            let end = result.index(clause.upperBound, offsetBy: letters.consumed)
            let prefix = String(result[..<clause.lowerBound])
            let suffix = String(result[end...])
            let earlierName = functionWord(spoken) ? previousContentWord(prefix) : spoken
            let similar = earlierName.map { name in
                Phonetics.words(in: prefix).filter { sameName($0, name) }
            } ?? []
            if earlierName != nil, !similar.isEmpty || containsWord(prefix, earlierName ?? "") {
                result = prefix + suffix
            } else if functionWord(spoken) {
                result = String(result[..<wordRange.upperBound]) + " is " + spelled + suffix
            } else {
                result = prefix + spelled + suffix
            }
            var replaced = Set<String>()
            for word in similar + [earlierName].compactMap({ $0 }) {
                let key = word.lowercased()
                guard replaced.insert(key).inserted else { continue }
                guard word.caseInsensitiveCompare(spelled) != .orderedSame else { continue }
                result = Glossary.replaceWholeWord(word, with: spelled, in: result)
                learned.append(Hit(spoken: word, spelled: spelled))
            }
            result = result.replacingOccurrences(of: "  ", with: " ")
            result = result.trimmingCharacters(in: .whitespacesAndNewlines)
            location = 0
        }
        let bare = applyBareLetters(result)
        result = bare.text
        learned.append(contentsOf: bare.learned)
        return (result, learned)
    }

    /// "Riley is R-E-I-L-L Y" with no "spelled". Only a run of separated letters counts.
    private static func applyBareLetters(_ text: String) -> (text: String, learned: [Hit]) {
        let pattern = #"\b([A-Za-z][A-Za-z']*)\s+is\s+"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return (text, [])
        }
        var result = text
        var learned: [Hit] = []
        var location = 0
        var guardrail = 0
        while guardrail < 6 {
            guardrail += 1
            let ns = result as NSString
            guard location < ns.length else { break }
            let search = NSRange(location: location, length: ns.length - location)
            guard let match = regex.firstMatch(in: result, range: search),
                  let wordRange = Range(match.range(at: 1), in: result),
                  let clause = Range(match.range, in: result)
            else { break }
            let spoken = String(result[wordRange])
            let after = String(result[clause.upperBound...])
            guard let letters = readLetters(after, allowOpenEnding: true),
                  letters.letters.count >= 3,
                  letters.consumed > letters.letters.count
            else {
                location = match.range.location + match.range.length
                continue
            }
            let spelled = styled(letters.letters)
            let end = result.index(clause.upperBound, offsetBy: letters.consumed)
            let prefix = String(result[..<clause.lowerBound])
            let suffix = String(result[end...])
            let name = functionWord(spoken) ? (previousContentWord(prefix) ?? spoken) : spoken
            let similar = Phonetics.words(in: prefix).filter { sameName($0, name) }
            if !similar.isEmpty || containsWord(prefix, name) {
                result = prefix + suffix
            } else {
                result = prefix + spelled + suffix
            }
            var replaced = Set<String>()
            for word in similar + [name] {
                let key = word.lowercased()
                guard replaced.insert(key).inserted else { continue }
                guard word.caseInsensitiveCompare(spelled) != .orderedSame else { continue }
                result = Glossary.replaceWholeWord(word, with: spelled, in: result)
                learned.append(Hit(spoken: word, spelled: spelled))
            }
            result = result.replacingOccurrences(of: "  ", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            location = 0
        }
        return (result, learned)
    }

    private static func styled(_ letters: String) -> String {
        let lower = letters.lowercased()
        guard let letter = lower.first else { return lower }
        return String(letter).uppercased() + lower.dropFirst()
    }

    /// Separate letters, or one all-caps token like JAYMES. An open ending is
    /// allowed so the notch can rewrite before the sentence is finished.
    private static func readSpelling(_ text: String, allowOpenEnding: Bool) -> (letters: String, consumed: Int)? {
        if let caps = readCapsWord(text) { return caps }
        return readLetters(text, allowOpenEnding: allowOpenEnding)
    }

    private static func readCapsWord(_ text: String) -> (letters: String, consumed: Int)? {
        var index = text.startIndex
        while index < text.endIndex, text[index] == " " { index = text.index(after: index) }
        let start = index
        while index < text.endIndex, text[index].isLetter { index = text.index(after: index) }
        let word = String(text[start..<index])
        guard word.count >= 2, word == word.uppercased(), word.contains(where: \.isLetter) else { return nil }
        if index < text.endIndex, ".,!?".contains(text[index]) {
            index = text.index(after: index)
        }
        return (word, text.distance(from: text.startIndex, to: index))
    }

    private static func normalizeDashes(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x2010, 0x2011, 0x2012, 0x2013, 0x2014, 0x2212:
                out.append("-")
            default:
                out.append(Character(scalar))
            }
        }
        return out
    }

    private static func functionWord(_ word: String) -> Bool {
        ["this", "that", "it", "its", "name", "word", "which", "he", "she", "they", "there", "here",
         "um", "uh", "okay", "well", "yeah", "so", "like"]
            .contains(word.lowercased())
    }

    /// The name a "that is spelled" phrase is correcting: the last real word before it.
    private static func previousContentWord(_ text: String) -> String? {
        Phonetics.words(in: text).reversed().first { word in
            word.count >= 2 && !functionWord(word)
        }
    }

    /// "Irve is a HERVE" names the real spelling. Earlier Irve and Irvey become Herve,
    /// and the correction sentence is removed.
    private static func applyIsA(_ text: String) -> (text: String, learned: [Hit]) {
        let pattern = #"\b([A-Za-z][A-Za-z']*)\s+is\s+an?\s+([A-Z][A-Z0-9]{2,})\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return (text, [])
        }
        var result = text
        var learned: [Hit] = []
        var guardrail = 0
        while guardrail < 6 {
            guardrail += 1
            let ns = result as NSString
            guard let match = regex.firstMatch(in: result, range: NSRange(location: 0, length: ns.length)),
                  let wordRange = Range(match.range(at: 1), in: result),
                  let capsRange = Range(match.range(at: 2), in: result),
                  let clause = Range(match.range, in: result)
            else { break }
            let spoken = String(result[wordRange])
            let spelled = styled(String(result[capsRange]))
            if spoken.caseInsensitiveCompare(spelled) == .orderedSame {
                break
            }
            var end = clause.upperBound
            if end < result.endIndex, ".,!?".contains(result[end]) {
                end = result.index(after: end)
            }
            let prefix = String(result[..<clause.lowerBound])
            let suffix = String(result[end...])
            let target = functionWord(spoken) ? previousContentWord(prefix) : spoken
            result = prefix + suffix
            var replaced: [String] = []
            if let target {
                replaced.append(target)
                for word in Phonetics.words(in: prefix) where word.caseInsensitiveCompare(target) != .orderedSame {
                    if Phonetics.matches(word, target) { replaced.append(word) }
                }
            }
            for word in replaced where word.caseInsensitiveCompare(spelled) != .orderedSame {
                result = Glossary.replaceWholeWord(word, with: spelled, in: result)
                learned.append(Hit(spoken: word, spelled: spelled))
            }
            result = result.replacingOccurrences(of: "  ", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return (result, learned)
    }

    /// "that's a lowercase A2X, not uppercase" → a2x, and the instruction is removed.
    private static func applyCase(_ text: String) -> String {
        let pattern = #"(?i)\b(?:(?:that|it)(?:'s|\s+is)\s+)?(?:a\s+)?(lower|upper)\s*case\s+([A-Za-z0-9]+)\b(?:\s*,?\s*not\s+(?:upper|lower)\s*case)?"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return text
        }
        var result = text
        var guardrail = 0
        while guardrail < 6 {
            guardrail += 1
            let ns = result as NSString
            guard let match = regex.firstMatch(in: result, range: NSRange(location: 0, length: ns.length)),
                  let kindRange = Range(match.range(at: 1), in: result),
                  let tokenRange = Range(match.range(at: 2), in: result),
                  let clause = Range(match.range, in: result)
            else { break }
            let token = String(result[tokenRange])
            let cased = String(result[kindRange]).lowercased().hasPrefix("upper")
                ? token.uppercased()
                : token.lowercased()
            let prefix = String(result[..<clause.lowerBound])
            var end = clause.upperBound
            if end < result.endIndex, ".,!?".contains(result[end]) {
                end = result.index(after: end)
            }
            let suffix = String(result[end...])
            result = Glossary.replaceWholeWord(token, with: cased, in: prefix + suffix)
        }
        return result.replacingOccurrences(of: "  ", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Kinchana and Kanchana are the same name said two ways.
    private static func sameName(_ heard: String, _ spoken: String) -> Bool {
        if heard.caseInsensitiveCompare(spoken) == .orderedSame { return true }
        guard heard.count >= 5, spoken.count >= 5, abs(heard.count - spoken.count) <= 2 else { return false }
        if Phonetics.matches(heard, spoken) { return true }
        return Phonetics.levenshtein(heard.lowercased(), spoken.lowercased()) <= 2
    }

    private static func containsWord(_ text: String, _ word: String) -> Bool {
        Glossary.replaceWholeWord(word, with: "\u{0}", in: text).contains("\u{0}")
    }

    /// Letters split by spaces, hyphens, or periods. A closing punctuation mark ends the run.
    private static func readLetters(_ text: String, allowOpenEnding: Bool) -> (letters: String, consumed: Int)? {
        var index = text.startIndex
        var letters = ""
        var terminated = false
        while index < text.endIndex {
            while index < text.endIndex, text[index] == " " || text[index] == "-" || text[index] == "·" || text[index] == "•" {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }
            let character = text[index]
            if character.isLetter {
                let next = text.index(after: index)
                if next < text.endIndex, text[next].isLetter { break }
                letters.append(character)
                index = next
                continue
            }
            if ".,!?".contains(character) {
                var look = text.index(after: index)
                while look < text.endIndex, text[look] == " " { look = text.index(after: look) }
                if look < text.endIndex, text[look].isLetter {
                    let afterLetter = text.index(after: look)
                    if afterLetter == text.endIndex || !text[afterLetter].isLetter {
                        index = text.index(after: index)
                        continue
                    }
                }
                terminated = true
                index = text.index(after: index)
                break
            }
            break
        }
        guard letters.count >= 2, terminated || allowOpenEnding else { return nil }
        let consumed = text.distance(from: text.startIndex, to: index)
        return (String(letters), consumed)
    }
}

@MainActor
final class DictationNotchSession: ObservableObject {
    static let shared = DictationNotchSession()

    /// Finished lines pasted at the cursor. Onboarding watches this for the one try.
    @Published private(set) var deliveries = 0

    /// Glossary pass. `learn` stores a new hearing of a saved word.
    var correct: (@MainActor (String, Bool) -> String)?
    /// Drops the dictation-only filler list. Meeting transcripts do not use this.
    var stripFillers: (@MainActor (String) -> String)?
    /// Saves a name the speaker spelled, so the next hearing uses that spelling.
    var learnSpelling: (@MainActor (String, String) -> Void)?
    private var engine = AVAudioEngine()
    private let box = TranscriberBox()
    /// The input device went away. The engine is already stopped; do not remove its tap.
    private var inputRetired = false
    private var inputObserver: NSObjectProtocol?
    private var transcriber: MeetingTranscriber?
    private var systemTranscriber: MeetingTranscriber?
    private var systemCapture: DictationSystemCapture?
    private var systemCommitted = ""
    private var systemDraft = ""
    /// Your line, without the computer's words. The bubble draws both.
    private var shownMine = ""
    private var startedSpeakerWatch = false
    private var speakerWatchStart: Date?
    private var didAskScreen = false
    private var hotKey: EventHotKeyRef?
    private var hotKeyHandler: EventHandlerRef?
    private var localModifierMonitor: Any?
    private var globalModifierMonitor: Any?
    private var chordDown = false
    private var chordSawKey = false
    private var tapInstalled = false
    private var listening = false
    private var starting = false
    private var finishing = false
    private var generation = 0
    private var committed = ""
    private var draft = ""
    private var cleanTask: Task<Void, Never>?
    private var cleanSource = ""
    private var cleanedForSource: String?
    private var cleanupCount = 0
    private var collapseTask: Task<Void, Never>?
    private var focusElement: AXUIElement?
    private var focusPID: pid_t?
    /// The app in front when dictation started. The paste goes back there.
    private var targetApp: NSRunningApplication?

    private init() {
        watchInputChanges()
    }

    /// Registers the shortcut from Settings with the system, so it fires even
    /// when another app is in front. Call again after the user picks a new one.
    func installHotkey() {
        promptAccessibility()
        installHandlerIfNeeded()
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        let shortcut = DictationShortcut.current
        if shortcut.isModifierOnly {
            installModifierChord(shortcut)
            return
        }
        removeModifierMonitors()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(shortcut.keyCode),
            Self.carbonModifiers(shortcut.modifiers),
            EventHotKeyID(signature: OSType(0x5448_4444), id: 1),
            GetApplicationEventTarget(),
            0,
            &ref
        )
        guard status == noErr else { return }
        hotKey = ref
    }

    /// Drops the system shortcut while Settings is listening for a new one.
    func suspendHotkey() {
        if let hotKey {
            UnregisterEventHotKey(hotKey)
            self.hotKey = nil
        }
        removeModifierMonitors()
    }

    /// Fn, Control, or Control-Option. Fires when those keys are released and no
    /// other key was pressed, so Control-C does not count as Control.
    private func installModifierChord(_ shortcut: DictationShortcut) {
        chordDown = false
        chordSawKey = false
        let handle: (NSEvent) -> Void = { [weak self] event in
            Task { @MainActor in self?.noteModifierChord(event, shortcut: shortcut) }
        }
        localModifierMonitor = NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged, .keyDown]) { event in
            handle(event)
            return event
        }
        globalModifierMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged, .keyDown], handler: handle)
    }

    private func removeModifierMonitors() {
        if let localModifierMonitor {
            NSEvent.removeMonitor(localModifierMonitor)
            self.localModifierMonitor = nil
        }
        if let globalModifierMonitor {
            NSEvent.removeMonitor(globalModifierMonitor)
            self.globalModifierMonitor = nil
        }
        chordDown = false
        chordSawKey = false
    }

    private func noteModifierChord(_ event: NSEvent, shortcut: DictationShortcut) {
        let wanted = shortcut.modifiers.intersection(DictationShortcut.trackedModifiers)
        guard !wanted.isEmpty else { return }
        let held = event.modifierFlags.intersection(DictationShortcut.trackedModifiers)
        if event.type == .keyDown {
            if chordDown { chordSawKey = true }
            return
        }
        if wanted.isSubset(of: held) {
            chordDown = true
            return
        }
        guard chordDown else { return }
        let sawKey = chordSawKey
        chordDown = false
        chordSawKey = false
        if !sawKey { toggle() }
    }

    func toggle() {
        let model = NotchController.shared.model
        guard model.capture?.isActive != true else { return }
        if listening || starting {
            beginStop()
            return
        }
        if finishing { return }
        switch model.mode {
        case .collapsed, .dictation:
            break
        case .consent, .meeting, .chatInput, .chatAnswer:
            return
        }
        captureFocus()
        generation &+= 1
        let token = generation
        starting = true
        committed = ""
        draft = ""
        systemCommitted = ""
        systemDraft = ""
        shownMine = ""
        cleanSource = ""
        cleanedForSource = nil
        cleanupCount = 0
        NotchController.shared.model.dictationVersions = []
        cleanTask?.cancel()
        collapseTask?.cancel()
        presentShelf(line: "")
        Task { await self.start(token) }
    }

    /// Click on the streaming line. Same as the shortcut's second press.
    func stopFromShelf() {
        if listening || starting {
            beginStop()
        } else if finishing {
            generation &+= 1
            finishing = false
            collapseNow()
        }
    }

    /// A meeting recording owns the microphone. Drop the shelf and stop.
    func yieldToMeeting() {
        guard NotchController.shared.model.mode == .dictation else { return }
        NotchController.shared.model.dismiss()
        NotchController.shared.syncVisibility()
    }

    /// Mic off, shelf state cleared. The caller has already left dictation mode.
    func halt() {
        let interrupted = (listening || starting) && !finishing
        if interrupted { DictationChime.stop() }
        collapseTask?.cancel()
        collapseTask = nil
        cleanTask?.cancel()
        cleanTask = nil
        generation &+= 1
        listening = false
        starting = false
        finishing = false
        committed = ""
        draft = ""
        focusElement = nil
        focusPID = nil
        targetApp = nil
        let model = NotchController.shared.model
        model.dictationListening = false
        model.dictationCleaning = false
        model.dictationLine = ""
        model.dictationVersions = []
        model.dictationLevel = 0
        DictationPill.shared.hide()
        Task { await self.teardown() }
    }

    private func presentShelf(line: String) {
        let model = NotchController.shared.model
        model.dictationLine = line
        model.dictationListening = line.isEmpty
        model.dictationCleaning = false
        if NotchController.shared.notchAllowed {
            DictationPill.shared.hide()
            model.mode = .dictation
            NotchController.shared.ensureVisible()
        } else {
            model.mode = .collapsed
            DictationPill.shared.show(model)
        }
    }

    private func start(_ token: Int) async {
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        let speech = await Self.speechAuthorized()
        guard generation == token else { return }
        guard mic, speech else {
            fail(mic ? "Speech recognition is off" : "Microphone access is off", token: token)
            return
        }

        let transcriber = MeetingTranscriber(source: .mic, locale: MeetingLanguageSetting.locale)
        transcriber.onUpdate = { [weak self] text, isFinal, _ in
            Task { @MainActor in
                self?.apply(text, isFinal: isFinal, token: token)
            }
        }
        transcriber.onError = { [weak self] error in
            Task { @MainActor in
                self?.fail(error.localizedDescription, token: token)
            }
        }
        self.transcriber = transcriber

        do {
            try await transcriber.start()
            guard generation == token else {
                await teardown()
                return
            }
            let wave = await openSystemAudio(token: token)
            guard generation == token else {
                await teardown()
                return
            }
            renewEngine()
            try installTap(feeding: transcriber, wave: wave)
        } catch {
            guard generation == token else { return }
            fail(error.localizedDescription, token: token)
            return
        }

        guard generation == token else {
            await teardown()
            return
        }
        starting = false
        listening = true
        NotchController.shared.model.dictationListening = true
        DictationChime.start()
    }

    /// A headset often reports no output rate until its link is up. The hardware
    /// format is the rate the mic actually has.
    private func tapFormat(_ input: AVAudioInputNode) -> AVAudioFormat? {
        let output = input.outputFormat(forBus: 0)
        if output.sampleRate > 0, output.channelCount > 0 { return output }
        let hardware = input.inputFormat(forBus: 0)
        if hardware.sampleRate > 0, hardware.channelCount > 0 { return hardware }
        return nil
    }

    private func installTap(feeding transcriber: MeetingTranscriber, wave: PlaybackWave?) throws {
        let input = engine.inputNode
        guard let format = tapFormat(input) else { throw DictationNotchError.noInput }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [box] buffer, _ in
            box.feed(buffer)
            wave?.append(buffer, source: .mic)
            let level = Self.microphoneLevel(buffer)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NotchController.shared.model.dictationLevel = level
                }
            }
        }
        tapInstalled = true
        box.set(transcriber)
        engine.prepare()
        try engine.start()
    }

    private nonisolated static func microphoneLevel(_ buffer: AVAudioPCMBuffer) -> CGFloat {
        guard let samples = buffer.floatChannelData?.pointee else { return 0 }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for index in 0..<count {
            let sample = samples[index]
            sum += sample * sample
        }
        let rms = sqrt(sum / Float(count))
        return CGFloat(min(1, rms * 8))
    }

    private func apply(_ text: String, isFinal: Bool, token: Int) {
        guard token == generation, listening else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let echo = micSpanIsEcho() || systemCapture?.wave.latestIsEcho() == true
        if isFinal {
            if !trimmed.isEmpty, !echo {
                committed = committed.isEmpty ? trimmed : committed + " " + trimmed
            }
            draft = ""
        } else if echo {
            draft = ""
        } else {
            draft = trimmed
        }
        let raw = [committed, draft].filter { !$0.isEmpty }.joined(separator: " ")
        guard !raw.isEmpty else {
            shownMine = ""
            refreshBubble()
            return
        }
        publish(raw, allowOpenEnding: true, learn: false)
    }

    private func polished(_ text: String, learn: Bool) -> String {
        correct?(text, learn) ?? text
    }

    private func withoutFillers(_ text: String) -> String {
        stripFillers?(text) ?? text
    }

    /// Spelling rule first, so the notch can show Jaymes before the model returns.
    /// The model then cleans that line in the background while speech continues.
    private func publish(_ raw: String, allowOpenEnding: Bool, learn: Bool) -> String {
        let spelled = SpellingCommand.apply(raw, allowOpenEnding: allowOpenEnding)
        if learn {
            for pair in spelled.learned {
                learnSpelling?(pair.spoken, pair.spelled)
            }
        }
        let line = withoutFillers(polished(spelled.text, learn: learn))
        record("raw", "Raw", raw)
        if spelled.text != raw {
            record("spelling", "Spelling", spelled.text)
        }
        if line != spelled.text {
            record("glossary", "Glossary", line)
        }
        shownMine = line
        if listening {
            scheduleClean(line)
            refreshBubble()
        } else {
            NotchController.shared.model.dictationLine = line
        }
        return line
    }

    private func record(_ id: String, _ label: String, _ text: String, force: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        var versions = NotchController.shared.model.dictationVersions
        if let index = versions.firstIndex(where: { $0.id == id }) {
            guard versions[index].text != trimmed else { return }
            versions[index].text = trimmed
        } else if force || versions.last?.text != trimmed {
            versions.append(DictationVersion(id: id, label: label, text: trimmed))
        } else {
            return
        }
        NotchController.shared.model.dictationVersions = versions
    }

    private func scheduleClean(_ line: String) {
        cleanTask?.cancel()
        cleanTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled, self.listening else { return }
            guard let cleaned = await NotchController.shared.model.engine?.cleanDictation(line) else { return }
            guard !Task.isCancelled, self.listening else { return }
            let current = self.polished(
                SpellingCommand.apply(self.currentRaw, allowOpenEnding: true).text,
                learn: false
            )
            guard current == line else { return }
            let text = self.withoutFillers(self.unwrap(cleaned))
            guard text != line else { return }
            self.cleanSource = line
            self.cleanedForSource = text
            self.cleanupCount += 1
            self.record("cleanup-\(self.cleanupCount)", "Cleanup \(self.cleanupCount)", text)
            self.shownMine = text
            self.refreshBubble()
        }
    }

    /// Your words, then the computer's, in the same line the bubble already draws.
    private func refreshBubble() {
        guard listening else { return }
        let model = NotchController.shared.model
        let line = liveShown(mine: shownMine)
        model.dictationLine = line
        model.dictationListening = line.isEmpty
    }

    private func liveShown(mine: String) -> String {
        let mine = mine.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = systemRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard systemCapture?.computerWasLoud == true, !other.isEmpty else { return mine }
        let them = speakerLabel().map { "\($0): \(other)" } ?? other
        if mine.isEmpty { return them }
        return "\(mine)  \(them)"
    }

    private var currentRaw: String {
        [committed, draft].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private var systemRaw: String {
        [systemCommitted, systemDraft].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Missing means on. The meeting recorder is untouched by this switch.
    private static var systemAudioEnabled: Bool {
        UserDefaults.standard.object(forKey: AppSettings.dictationSystemAudioKey) as? Bool ?? true
    }

    private static var speakerIDEnabled: Bool {
        UserDefaults.standard.object(forKey: AppSettings.dictationSpeakerIDKey) as? Bool ?? true
    }

    /// Opens the computer's audio when the switch is on and Screen Recording is allowed.
    /// A refusal leaves dictation on the microphone.
    private func openSystemAudio(token: Int) async -> PlaybackWave? {
        guard Self.systemAudioEnabled, screenCaptureAllowed() else { return nil }
        let capture = DictationSystemCapture()
        let system = MeetingTranscriber(source: .system, locale: MeetingLanguageSetting.locale)
        system.onUpdate = { [weak self] text, isFinal, _ in
            Task { @MainActor in
                self?.applySystem(text, isFinal: isFinal, token: token)
            }
        }
        do {
            try await system.start()
            guard generation == token else {
                await system.stop()
                return nil
            }
            try await capture.start()
            capture.setTranscriber(system)
            systemTranscriber = system
            systemCapture = capture
            if Self.speakerIDEnabled {
                speakerWatchStart = Date()
                startedSpeakerWatch = true
                SpeakerVisionMonitor.shared.start()
            }
            return capture.wave
        } catch {
            await system.stop()
            await capture.stop()
            return nil
        }
    }

    private func screenCaptureAllowed() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        guard !didAskScreen else { return false }
        didAskScreen = true
        return CGRequestScreenCaptureAccess()
    }

    private func applySystem(_ text: String, isFinal: Bool, token: Int) {
        guard token == generation, listening || finishing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if isFinal {
            if !trimmed.isEmpty {
                systemCommitted = systemCommitted.isEmpty ? trimmed : systemCommitted + " " + trimmed
            }
            systemDraft = ""
        } else {
            systemDraft = trimmed
        }
        refreshBubble()
    }

    /// The microphone stretch is the speakers, so it stays out of your line.
    private func micSpanIsEcho() -> Bool {
        guard let wave = systemCapture?.wave, let span = transcriber?.audioSpan else { return false }
        return wave.echoFraction(from: span.start, to: span.end) >= 0.6
    }

    /// The lit tile during this dictation. Your own name is left off.
    private func speakerLabel() -> String? {
        guard startedSpeakerWatch, let start = speakerWatchStart else { return nil }
        let monitor = SpeakerVisionMonitor.shared
        let name = monitor.timeline.dominantName(from: start, to: Date())?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let name, !name.isEmpty else { return nil }
        if let local = monitor.localName?.trimmingCharacters(in: .whitespacesAndNewlines),
           !local.isEmpty,
           name.caseInsensitiveCompare(local) == .orderedSame {
            return nil
        }
        return name
    }

    private static func joinedLine(mine: String, other: String, name: String?) -> String {
        let mine = mine.trimmingCharacters(in: .whitespacesAndNewlines)
        let other = other.trimmingCharacters(in: .whitespacesAndNewlines)
        var parts: [String] = []
        if !mine.isEmpty { parts.append(mine) }
        if !other.isEmpty {
            if let name, !name.isEmpty {
                parts.append("\(name): \(other)")
            } else {
                parts.append(other)
            }
        }
        return parts.joined(separator: "\n\n")
    }

    private func beginStop() {
        DictationChime.stop()
        cleanTask?.cancel()
        captureFocus()
        if systemCapture?.wave.latestIsEcho() == true { draft = "" }
        let mine = publish(currentRaw, allowOpenEnding: true, learn: true)
        let dropMine = micSpanIsEcho()
        let other = systemRaw
        let keepOther = systemCapture?.computerWasLoud == true && !other.isEmpty
        let name = keepOther ? speakerLabel() : nil
        generation &+= 1
        let token = generation
        listening = false
        starting = false
        finishing = true
        let model = NotchController.shared.model
        model.dictationListening = false
        model.dictationCleaning = true
        let element = focusElement
        let app = targetApp
        Task {
            await self.teardown()
            guard token == self.generation else { return }
            let spoken = dropMine ? "" : mine
            guard !spoken.isEmpty || keepOther else {
                self.finishing = false
                model.dictationCleaning = false
                self.collapseNow()
                return
            }
            let format = UserDefaults.standard.object(forKey: AppSettings.dictationAutoFormatKey) as? Bool ?? true
            let cleaned = spoken.isEmpty ? "" : await model.engine?.cleanDictation(spoken, format: format)
            guard token == self.generation else { return }
            let rewritten = spoken.isEmpty
                ? ""
                : SpellingCommand.apply(self.unwrap(cleaned ?? spoken), allowOpenEnding: true).text
            let yours = self.withoutFillers(self.polished(rewritten, learn: false))
            let theirs = keepOther
                ? self.withoutFillers(self.polished(other, learn: false))
                : ""
            let final = Self.joinedLine(mine: yours, other: theirs, name: name)
            guard !final.isEmpty else {
                self.finishing = false
                model.dictationCleaning = false
                self.collapseNow()
                return
            }
            model.dictationCleaning = false
            model.dictationLine = final
            DictationHistory.shared.add(final)
            await self.deliver(final, element: element, app: app)
            self.finishing = false
            self.collapseNow()
        }
    }

    private func fail(_ message: String, token: Int) {
        guard token == generation else { return }
        listening = false
        starting = false
        finishing = false
        NotchController.shared.model.dictationListening = false
        NotchController.shared.model.dictationLine = message
        Task { await self.teardown() }
        scheduleCollapse(token)
    }

    private func scheduleCollapse(_ token: Int) {
        collapseTask?.cancel()
        collapseTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled, token == self.generation, !self.listening, !self.starting else { return }
            self.collapseNow()
        }
    }

    private func collapseNow() {
        collapseTask?.cancel()
        collapseTask = nil
        committed = ""
        draft = ""
        systemCommitted = ""
        systemDraft = ""
        shownMine = ""
        cleanSource = ""
        cleanedForSource = nil
        focusElement = nil
        focusPID = nil
        targetApp = nil
        let model = NotchController.shared.model
        model.dictationLine = ""
        model.dictationVersions = []
        model.dictationListening = false
        model.dictationCleaning = false
        model.dictationLevel = 0
        DictationPill.shared.hide()
        if model.mode == .dictation {
            model.mode = .collapsed
        }
        NotchController.shared.syncVisibility()
    }

    private func teardown() async {
        let capture = systemCapture
        systemCapture = nil
        capture?.setTranscriber(nil)
        let system = systemTranscriber
        systemTranscriber = nil
        await capture?.stop()
        await system?.stop()
        if startedSpeakerWatch {
            startedSpeakerWatch = false
            speakerWatchStart = nil
            if NotchController.shared.model.capture?.isActive != true {
                SpeakerVisionMonitor.shared.stop()
            }
        }
        renewEngine()
        let current = transcriber
        transcriber = nil
        await current?.stop()
    }

    /// Drops the engine that was bound to the previous input. A new one opens
    /// whatever macOS has selected the next time dictation starts.
    private func renewEngine() {
        box.set(nil)
        if tapInstalled, !inputRetired, engine.isRunning {
            engine.inputNode.removeTap(onBus: 0)
        }
        tapInstalled = false
        if engine.isRunning { engine.stop() }
        engine = AVAudioEngine()
        inputRetired = false
    }

    private func watchInputChanges() {
        guard inputObserver == nil else { return }
        inputObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: nil,
            queue: nil
        ) { [weak self] note in
            Task { @MainActor in
                self?.inputChanged(note)
            }
        }
    }

    /// Posted after the engine has already stopped. Touching it here crashes,
    /// so the tap is left in place and the engine is replaced on the next turn.
    private func inputChanged(_ note: Notification) {
        guard let changed = note.object as? AVAudioEngine, changed === engine else { return }
        // Starting the engine can post this while the mic is still there.
        guard !engine.isRunning else { return }
        inputRetired = true
        guard listening else { return }
        generation &+= 1
        listening = false
        starting = false
        finishing = false
        DictationChime.stop()
        collapseNow()
        Task { await self.teardown() }
    }

    private func unwrap(_ text: String) -> String {
        var line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if line.hasPrefix("\""), line.hasSuffix("\""), line.count >= 2 {
            line = String(line.dropFirst().dropLast())
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func speechAuthorized() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    // MARK: - Shortcut

    private func installHandlerIfNeeded() {
        guard hotKeyHandler == nil else { return }
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard),
            eventKind: UInt32(kEventHotKeyPressed)
        )
        let pointer = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return OSStatus(eventNotHandledErr) }
            let session = Unmanaged<DictationNotchSession>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    session.toggle()
                }
            }
            return noErr
        }, 1, &spec, pointer, &hotKeyHandler)
    }

    private static func carbonModifiers(_ modifiers: NSEvent.ModifierFlags) -> UInt32 {
        var mask: UInt32 = 0
        if modifiers.contains(.command) { mask |= UInt32(cmdKey) }
        if modifiers.contains(.shift) { mask |= UInt32(shiftKey) }
        if modifiers.contains(.option) { mask |= UInt32(optionKey) }
        if modifiers.contains(.control) { mask |= UInt32(controlKey) }
        return mask
    }

    private var didPromptAccessibility = false

    /// Ask once per launch. A rebuild often fails the trust check even when the
    /// switch is already on, and asking again on every paste reopens Settings.
    private func promptAccessibility() {
        guard !AXIsProcessTrusted(), !didPromptAccessibility else { return }
        didPromptAccessibility = true
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        let options = [key: true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(options)
    }

    // MARK: - Paste at the cursor

    private func captureFocus() {
        let mine = NSRunningApplication.current.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != mine {
            targetApp = front
        }
        let system = AXUIElementCreateSystemWide()
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXUIElementGetTypeID()
        else { return }
        let element = value as! AXUIElement
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        guard pid != mine, !isSecure(element) else { return }
        focusElement = element
        focusPID = pid
    }

    private func deliver(_ text: String, element: AXUIElement?, app: NSRunningApplication?) async {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return }
        deliveries += 1
        let target = app?.isTerminated == false ? app : nil
        if let target, target.processIdentifier != NSRunningApplication.current.processIdentifier {
            target.activate(options: [.activateIgnoringOtherApps])
            for _ in 0..<30 {
                if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier {
                    break
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
            try? await Task.sleep(for: .milliseconds(80))
        }
        if let element, Self.isEditableText(element), insert(line, into: element) { return }
        await pasteWithClipboard(line, pid: target?.processIdentifier ?? focusPID)
    }

    private static func isEditableText(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success,
              let role = value as? String
        else { return false }
        return role == (kAXTextFieldRole as String)
            || role == (kAXTextAreaRole as String)
            || role == "AXComboBox"
            || role == "AXSearchField"
    }

    private func insert(_ text: String, into element: AXUIElement) -> Bool {
        guard !isSecure(element) else { return false }
        AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
        guard AXUIElementSetAttributeValue(element, kAXSelectedTextAttribute as CFString, text as CFTypeRef) == .success else {
            return false
        }
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success,
              let current = value as? String
        else { return true }
        return current.contains(text)
    }

    private func isSecure(_ element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &value) == .success,
              let role = value as? String
        else { return false }
        return role == (kAXSecureTextFieldSubrole as String) || role.localizedCaseInsensitiveContains("secure")
    }

    private func pasteWithClipboard(_ text: String, pid: pid_t?) async {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.pasteboardItems?.map { item -> NSPasteboardItem in
            let copy = NSPasteboardItem()
            for type in item.types {
                if let data = item.data(forType: type) {
                    copy.setData(data, forType: type)
                }
            }
            return copy
        }
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        guard AXIsProcessTrusted() else {
            promptAccessibility()
            return
        }
        postCommandV(to: pid)
        _ = saved
        try? await Task.sleep(for: .milliseconds(450))
    }

    private func postCommandV(to pid: pid_t?) {
        let source = CGEventSource(stateID: .combinedSessionState)
        let key = CGKeyCode(kVK_ANSI_V)
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false)
        else { return }
        down.flags = .maskCommand
        up.flags = .maskCommand
        if let pid, pid != NSRunningApplication.current.processIdentifier {
            down.postToPid(pid)
            up.postToPid(pid)
        } else {
            down.post(tap: .cgSessionEventTap)
            up.post(tap: .cgSessionEventTap)
        }
    }
}

/// Bottom-center stand-in for dictation when the notch is turned off.
@MainActor
final class DictationPill {
    static let shared = DictationPill()
    private var panel: NSPanel?
    private init() {}

    func show(_ model: NotchModel) {
        guard panel == nil else { reposition(); return }
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let size = NSSize(width: 236, height: 52)
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        let host = NSHostingView(rootView: DictationPillView(model: model))
        host.frame = NSRect(origin: .zero, size: size)
        host.autoresizingMask = [.width, .height]
        panel.contentView = host
        self.panel = panel
        reposition(on: screen)
        panel.orderFrontRegardless()
    }

    func hide() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func reposition(on screen: NSScreen? = nil) {
        guard let panel, let screen = screen ?? panel.screen ?? NSScreen.main else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        panel.setFrame(NSRect(
            x: visible.midX - size.width / 2,
            y: visible.minY + 56,
            width: size.width,
            height: size.height
        ), display: true)
    }
}

private struct DictationPillView: View {
    @ObservedObject var model: NotchModel
    @Environment(\.colorScheme) private var scheme

    private var fill: Color { scheme == .dark ? .black : .white }
    private var ink: Color { scheme == .dark ? Color(white: 0.82) : Color(white: 0.28) }

    var body: some View {
        let spoken = model.dictationLine.trimmingCharacters(in: .whitespacesAndNewlines)
        let waiting = model.dictationCleaning || (spoken.isEmpty && model.dictationListening)
        HStack(spacing: 8) {
            if model.dictationListening || model.dictationCleaning {
                Image(systemName: "waveform")
                    .font(.system(size: 12, weight: .medium))
                    .symbolEffect(.variableColor.iterative, options: .repeating)
                    .foregroundStyle(ink)
                    .accessibilityHidden(true)
            }
            if waiting {
                Color.clear.frame(height: 12)
            } else {
                Text(spoken)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(ink)
                    .lineLimit(1)
                    .truncationMode(.head)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background {
            Capsule()
                .fill(fill)
                .shadow(color: .black.opacity(scheme == .dark ? 0.28 : 0.12), radius: 2, y: 1)
        }
        .padding(6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(model.dictationCleaning ? "Cleaning" : (waiting ? "Listening" : spoken))
    }
}

/// Quiet low tones. Stop is the same two notes as start, in reverse.
/// Both stay under 250 Hz so they are not bright.
private enum DictationChime {
    private static var playing: NSSound?
    private static let rising: [(Double, Double)] = [(196, 0.06), (233, 0.08)]

    static func start() {
        play(notes: rising, gap: 0.018, level: 0.07)
    }

    static func stop() {
        play(notes: Array(rising.reversed()), gap: 0.018, level: 0.07)
    }

    private static func play(notes: [(Double, Double)], gap: Double, level: Double) {
        guard let sound = NSSound(data: wav(notes: notes, gap: gap, level: level)) else { return }
        playing = sound
        sound.play()
    }

    private static func wav(notes: [(Double, Double)], gap: Double, level: Double) -> Data {
        let rate = 22_050
        var samples: [Int16] = []
        let gapCount = Int(gap * Double(rate))
        for (index, note) in notes.enumerated() {
            let count = Int(note.1 * Double(rate))
            let attack = min(Int(0.012 * Double(rate)), count / 3)
            for i in 0..<count {
                let envelope: Double
                if i < attack {
                    envelope = Double(i) / Double(max(attack, 1))
                } else {
                    let rest = Double(count - i) / Double(max(count - attack, 1))
                    envelope = rest * rest
                }
                let t = Double(i) / Double(rate)
                let tone = sin(2 * Double.pi * note.0 * t)
                let sample = tone * envelope * level * Double(Int16.max)
                samples.append(Int16(sample.rounded()))
            }
            if index < notes.count - 1 {
                samples.append(contentsOf: repeatElement(0, count: gapCount))
            }
        }

        var data = Data()
        func append(_ string: String) { data.append(contentsOf: string.utf8) }
        func append16(_ value: UInt16) {
            data.append(UInt8(value & 0xff))
            data.append(UInt8(value >> 8))
        }
        func append32(_ value: UInt32) {
            append16(UInt16(value & 0xffff))
            append16(UInt16(value >> 16))
        }
        let dataBytes = samples.count * 2
        append("RIFF")
        append32(UInt32(36 + dataBytes))
        append("WAVE")
        append("fmt ")
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(rate))
        append32(UInt32(rate * 2))
        append16(2)
        append16(16)
        append("data")
        append32(UInt32(dataBytes))
        for sample in samples {
            append16(UInt16(bitPattern: sample))
        }
        return data
    }
}

private enum DictationNotchError: LocalizedError {
    case noInput

    var errorDescription: String? {
        switch self {
        case .noInput: return "No microphone is available"
        }
    }
}

/// Display audio for one dictation. The microphone stays a separate listener.
private final class DictationSystemCapture: NSObject, SCStreamOutput, SCStreamDelegate {
    let wave = PlaybackWave()
    private let box = TranscriberBox()
    private let queue = DispatchQueue(label: "com.thread.dictation.system")
    private let lock = NSLock()
    private var stream: SCStream?
    private var heardLoud = false

    var computerWasLoud: Bool {
        lock.lock()
        defer { lock.unlock() }
        return heardLoud
    }

    func setTranscriber(_ transcriber: MeetingTranscriber?) {
        box.set(transcriber)
    }

    func start() async throws {
        wave.setActive(true)
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw DictationNotchError.noInput
        }
        let filter = SCContentFilter(display: display, excludingWindows: [])
        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 6)
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()
        self.stream = stream
    }

    func stop() async {
        if let stream {
            try? await stream.stopCapture()
        }
        stream = nil
        box.set(nil)
        wave.setActive(false)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, sampleBuffer.isValid, let pcm = sampleBuffer.makePCMBuffer() else { return }
        if Self.isLoud(pcm) {
            lock.lock()
            heardLoud = true
            lock.unlock()
        }
        wave.append(pcm, source: .system)
        box.feed(pcm)
    }

    /// The same loudness a meeting treats as the call, not a quiet floor.
    private static func isLoud(_ buffer: AVAudioPCMBuffer) -> Bool {
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0, let data = buffer.floatChannelData else { return false }
        var sum: Float = 0
        let scale = 1 / Float(channels)
        for channel in 0..<channels {
            let samples = data[channel]
            for index in 0..<frames {
                sum += abs(samples[index]) * scale
            }
        }
        return sum / Float(frames) >= 0.02
    }
}
