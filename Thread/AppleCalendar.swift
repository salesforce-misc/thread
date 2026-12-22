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
import EventKit
import Foundation
import SwiftUI

/// Today's events from Calendar.app. Access is the system Calendar permission.
/// Choices of which calendars appear are saved. The events themselves are not.
enum AppleCalendar {
    static let choicesKey = "calendar.choices"
    /// Thread stops reading Calendar until Connect on Home. The system permission stays.
    static let disconnectedKey = "calendar.disconnected"
}

struct CalendarJoin: Equatable {
    let url: URL
    /// Asset name already in the app: GoogleMeet, Zoom, or Teams.
    let icon: String
}

struct CalendarEventItem: Identifiable, Equatable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let allDay: Bool
    let notes: AttributedString
    let participants: [String]
    /// Mailbox addresses from the calendar invite, when Calendar has one.
    let participantEmails: [String]
    let join: CalendarJoin?

    /// Time under the title. A live event prefixes this with “Now”.
    var schedule: String {
        if allDay { return "All day" }
        let startText = start.formatted(date: .omitted, time: .shortened)
        let endText = end.formatted(date: .omitted, time: .shortened)
        if startText == endText { return startText }
        return "\(startText) – \(endText)"
    }

    var isNow: Bool {
        guard !allDay else { return false }
        let now = Date()
        return start <= now && now < end
    }
}

struct CalendarChoice: Identifiable, Equatable {
    let id: String
    let title: String
    let source: String
    var included: Bool
}

enum CalendarAccess: Equatable {
    case notAsked
    case denied
    case allowed
}

struct AppleCalendarSettingsPane: View {
    @ObservedObject private var calendar = AppleCalendarController.shared

    var body: some View {
        Section("Calendar") {
            switch calendar.access {
            case .allowed where calendar.isConnected:
                Text("Today’s events show on Home. Thread does not save them. Holidays and birthdays start off.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                if calendar.calendars.isEmpty {
                    Text("No calendars are on this Mac.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(calendar.calendars) { item in
                        Toggle(isOn: Binding(
                            get: { item.included },
                            set: { calendar.setIncluded(item.id, $0) }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(item.title)
                                if !item.source.isEmpty {
                                    Text(item.source)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                Button("Disconnect") {
                    calendar.disconnect()
                }
            case .allowed:
                Text("Calendar is disconnected. Authenticate to show today’s events on Home again.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(calendar.isBusy ? "Waiting for Calendar…" : "Authenticate") {
                    calendar.connect()
                }
                .disabled(calendar.isBusy)
            case .denied:
                Text("Calendar access is off. Turn on Calendars for \(calendar.appName) in System Settings, under Privacy & Security.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button("Open System Settings") {
                    calendar.openPrivacySettings()
                }
            case .notAsked:
                Text("Thread reads today’s events from the calendars already on this Mac.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Button(calendar.isBusy ? "Waiting for Calendar…" : "Authenticate") {
                    calendar.connect()
                }
                .disabled(calendar.isBusy)
            }
            if let error = calendar.lastError, calendar.access != .allowed {
                Text(error)
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            calendar.refreshAccess()
        }
    }
}

@MainActor
final class AppleCalendarController: ObservableObject {
    static let shared = AppleCalendarController()

    @Published private(set) var access: CalendarAccess = .notAsked
    @Published private(set) var isBusy = false
    @Published private(set) var calendars: [CalendarChoice] = []
    @Published private(set) var events: [CalendarEventItem] = []
    @Published private(set) var lastError: String?
    @Published private(set) var includedCount = 0
    /// Set from Settings. System access can stay granted while Thread stays off the calendar.
    @Published private(set) var disconnected = UserDefaults.standard.bool(forKey: AppleCalendar.disconnectedKey)

    var hasAccess: Bool { access == .allowed }
    /// Reading events, and showing them on Home. Off after Disconnect until Connect.
    var isConnected: Bool { hasAccess && !disconnected }

    var appName: String {
        let display = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String
        let name = display?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return name.isEmpty ? "Thread" : name
    }

    private let store = EKEventStore()

    private init() {
        RetiredGoogleSignIn.delete()
        refreshAccess()
        if isConnected {
            reloadCalendars()
            Task { await refreshEvents() }
        }
        NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: store,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshAccess()
                guard self?.isConnected == true else { return }
                self?.reloadCalendars()
                await self?.refreshEvents()
            }
        }
    }

    func refreshAccess() {
        access = Self.access(for: EKEventStore.authorizationStatus(for: .event))
        if access != .allowed {
            calendars = []
            events = []
            includedCount = 0
        }
    }

    func requestAccess() {
        guard !isBusy, access == .notAsked else { return }
        isBusy = true
        lastError = nil
        Task {
            defer { isBusy = false }
            do {
                let granted = try await store.requestFullAccessToEvents()
                access = granted ? .allowed : .denied
                guard granted else { return }
                setDisconnected(false)
                reloadCalendars()
                await refreshEvents()
            } catch {
                access = Self.access(for: EKEventStore.authorizationStatus(for: .event))
                if access != .allowed {
                    lastError = "Calendar access was not granted."
                }
            }
        }
    }

    /// Home’s Connect pill. Asks the system the first time, reopens a disconnect, and
    /// sends a denied permission to System Settings.
    func connect() {
        if access == .denied {
            openPrivacySettings()
            return
        }
        setDisconnected(false)
        if access == .notAsked {
            requestAccess()
            return
        }
        reloadCalendars()
        Task { await refreshEvents() }
    }

    /// Stops reading Calendar. The system permission is left as it is.
    func disconnect() {
        setDisconnected(true)
        events = []
        calendars = []
        includedCount = 0
        lastError = nil
    }

    func openPrivacySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Calendars",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars",
        ]
        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            if NSWorkspace.shared.open(url) { return }
        }
    }

    func setIncluded(_ id: String, _ included: Bool) {
        var choices = Self.choices
        choices[id] = included
        UserDefaults.standard.set(choices, forKey: AppleCalendar.choicesKey)
        reloadCalendars()
        Task { await refreshEvents() }
    }

    func refreshEvents() async {
        refreshAccess()
        guard isConnected else {
            events = []
            return
        }
        reloadCalendars()
        let selected = store.calendars(for: .event).filter { Self.includes($0) }
        includedCount = selected.count
        guard !selected.isEmpty else {
            events = []
            lastError = nil
            return
        }
        var calendar = Calendar.current
        calendar.timeZone = .current
        let start = calendar.startOfDay(for: Date())
        guard let end = calendar.date(byAdding: .day, value: 1, to: start) else { return }
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: selected)
        let matched = store.events(matching: predicate)
        events = matched.compactMap(Self.item(from:)).sorted { $0.start < $1.start }
        lastError = nil
    }

    private func setDisconnected(_ value: Bool) {
        disconnected = value
        UserDefaults.standard.set(value, forKey: AppleCalendar.disconnectedKey)
    }

    private func reloadCalendars() {
        guard hasAccess else {
            calendars = []
            includedCount = 0
            return
        }
        calendars = store.calendars(for: .event)
            .map { calendar in
                CalendarChoice(
                    id: calendar.calendarIdentifier,
                    title: calendar.title,
                    source: calendar.source.title,
                    included: Self.includes(calendar)
                )
            }
            .sorted {
                if $0.source != $1.source { return $0.source.localizedCaseInsensitiveCompare($1.source) == .orderedAscending }
                return $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
        includedCount = calendars.filter(\.included).count
    }

    private static func access(for status: EKAuthorizationStatus) -> CalendarAccess {
        switch status {
        case .fullAccess, .authorized:
            return .allowed
        case .denied, .restricted, .writeOnly:
            return .denied
        case .notDetermined:
            return .notAsked
        @unknown default:
            return .denied
        }
    }

    private static var choices: [String: Bool] {
        let raw = UserDefaults.standard.dictionary(forKey: AppleCalendar.choicesKey) ?? [:]
        var choices: [String: Bool] = [:]
        for (key, value) in raw {
            if let on = value as? Bool {
                choices[key] = on
            } else if let number = value as? NSNumber {
                choices[key] = number.boolValue
            }
        }
        return choices
    }

    private static func includes(_ calendar: EKCalendar) -> Bool {
        if let choice = choices[calendar.calendarIdentifier] { return choice }
        return !defaultsOff(calendar)
    }

    private static func defaultsOff(_ calendar: EKCalendar) -> Bool {
        if calendar.type == .birthday { return true }
        let title = calendar.title.lowercased()
        return title.contains("holiday") || title.contains("birthday")
    }

    private static func item(from event: EKEvent) -> CalendarEventItem? {
        guard event.status != .canceled, let start = event.startDate else { return nil }
        if let attendees = event.attendees,
           attendees.contains(where: { $0.isCurrentUser && $0.participantStatus == .declined }) {
            return nil
        }
        let title = event.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = title.isEmpty ? "Busy" : title
        let stamp = start.timeIntervalSince1970
        let id = "\(event.eventIdentifier ?? name)-\(stamp)"
        return CalendarEventItem(
            id: id,
            title: name,
            start: start,
            end: event.endDate ?? start,
            allDay: event.isAllDay,
            notes: richNotes(event.notes),
            participants: participantNames(event),
            participantEmails: participantEmails(event),
            join: meetingJoin(event)
        )
    }

    private static func richNotes(_ raw: String?) -> AttributedString {
        let cleaned = cleanedNotes(raw)
        guard !cleaned.isEmpty else { return AttributedString() }
        let rendered = looksLikeHTML(cleaned) ? renderHTML(cleaned) : plainNotes(cleaned)
        return trimEnds(collapseNewlines(rendered))
    }

    private static func looksLikeHTML(_ text: String) -> Bool {
        text.range(of: #"<[/!]?[a-zA-Z]"#, options: .regularExpression) != nil
    }

    private static func plainNotes(_ text: String) -> AttributedString {
        notePiece(text, bold: false, italic: false, link: nil)
    }

    private static func notePiece(_ text: String, bold: Bool, italic: Bool, link: URL?) -> AttributedString {
        var piece = AttributedString(text)
        var font = Font.system(size: 13, weight: bold ? .semibold : .regular)
        if italic { font = font.italic() }
        piece.font = font
        if let link {
            piece.link = link
            piece.foregroundColor = .accentColor
            piece.underlineStyle = .single
        } else {
            piece.foregroundColor = .secondary
        }
        return piece
    }

    private struct NoteFrame {
        var tag: String
        var bold: Bool
        var italic: Bool
        var link: URL?
    }

    private static func renderHTML(_ html: String) -> AttributedString {
        var result = AttributedString()
        var stack = [NoteFrame(tag: "", bold: false, italic: false, link: nil)]
        var buffer = ""
        var index = html.startIndex

        func flush() {
            guard !buffer.isEmpty else { return }
            let text = decodeEntities(buffer)
            buffer = ""
            guard !text.isEmpty, let frame = stack.last else { return }
            result.append(notePiece(text, bold: frame.bold, italic: frame.italic, link: frame.link))
        }
        func newline() {
            flush()
            var piece = AttributedString("\n")
            piece.font = .system(size: 13)
            result.append(piece)
        }
        func apply(tag raw: String) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.hasPrefix("!") else { return }
            let closing = trimmed.hasPrefix("/")
            let body = closing ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces) : trimmed
            let name = body.split(whereSeparator: { $0 == " " || $0 == "/" || $0 == "\t" }).first
                .map { String($0).lowercased() } ?? ""
            guard !name.isEmpty else { return }
            if name == "br" || name == "hr" {
                newline()
                return
            }
            if closing {
                if let match = stack.lastIndex(where: { $0.tag == name }) {
                    stack.removeSubrange(match...)
                }
                if name == "p" || name == "div" || name == "li" || name == "tr" || name.hasPrefix("h") {
                    newline()
                }
                return
            }
            switch name {
            case "b", "strong":
                var next = stack.last ?? NoteFrame(tag: name, bold: true, italic: false, link: nil)
                next.tag = name
                next.bold = true
                stack.append(next)
            case "i", "em":
                var next = stack.last ?? NoteFrame(tag: name, bold: false, italic: true, link: nil)
                next.tag = name
                next.italic = true
                stack.append(next)
            case "a":
                var next = stack.last ?? NoteFrame(tag: name, bold: false, italic: false, link: nil)
                next.tag = "a"
                next.link = href(in: body)
                stack.append(next)
            case "p", "div", "tr", "ul", "ol":
                if let last = result.characters.last, last != "\n" { newline() }
            case "li":
                if let last = result.characters.last, last != "\n" { newline() }
                result.append(notePiece("• ", bold: false, italic: false, link: nil))
            default:
                break
            }
        }

        while index < html.endIndex {
            if html[index] == "<", let close = html[index...].firstIndex(of: ">") {
                flush()
                apply(tag: String(html[html.index(after: index)..<close]))
                index = html.index(after: close)
                continue
            }
            buffer.append(html[index])
            index = html.index(after: index)
        }
        flush()
        return result
    }

    private static func href(in tag: String) -> URL? {
        guard let key = tag.range(of: "href", options: .caseInsensitive) else { return nil }
        var index = key.upperBound
        while index < tag.endIndex, tag[index] == " " || tag[index] == "=" {
            index = tag.index(after: index)
        }
        guard index < tag.endIndex else { return nil }
        let quote = tag[index]
        let value: String
        if quote == "\"" || quote == "'" {
            let start = tag.index(after: index)
            guard let end = tag[start...].firstIndex(of: quote) else { return nil }
            value = String(tag[start..<end])
        } else {
            let end = tag[index...].firstIndex(where: { $0 == " " || $0 == "/" }) ?? tag.endIndex
            value = String(tag[index..<end])
        }
        let decoded = decodeEntities(value)
        if let url = URL(string: decoded) { return url }
        return URL(string: decoded.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? decoded)
    }

    private static func decodeEntities(_ text: String) -> String {
        var text = text.replacingOccurrences(of: "&amp;", with: "&")
        let named = [
            "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&apos;": "'", "&#39;": "'", "&nbsp;": "\u{00a0}",
        ]
        for (entity, symbol) in named {
            text = text.replacingOccurrences(of: entity, with: symbol)
        }
        guard let regex = try? NSRegularExpression(pattern: #"&#(x?[0-9A-Fa-f]+);"#) else { return text }
        let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed()
        for match in matches {
            guard let whole = Range(match.range, in: text),
                  let digits = Range(match.range(at: 1), in: text) else { continue }
            let token = String(text[digits])
            let scalar: UInt32?
            if token.lowercased().hasPrefix("x") {
                scalar = UInt32(token.dropFirst(), radix: 16)
            } else {
                scalar = UInt32(token)
            }
            guard let scalar, let character = UnicodeScalar(scalar) else { continue }
            text.replaceSubrange(whole, with: String(character))
        }
        return text
    }

    private static func collapseNewlines(_ source: AttributedString) -> AttributedString {
        var result = AttributedString()
        var newlines = 0
        for run in source.runs {
            let chunk = String(source[run.range].characters)
            var piece = ""
            for character in chunk {
                if character == "\n" {
                    newlines += 1
                    if newlines <= 2 { piece.append(character) }
                } else {
                    newlines = 0
                    piece.append(character)
                }
            }
            guard !piece.isEmpty else { continue }
            var part = AttributedString(piece)
            part.font = run.font
            part.foregroundColor = run.foregroundColor
            part.link = run.link
            part.underlineStyle = run.underlineStyle
            result.append(part)
        }
        return result
    }

    private static func trimEnds(_ source: AttributedString) -> AttributedString {
        var text = source
        while let first = text.characters.first, first.isWhitespace {
            text.characters.removeFirst()
        }
        while let last = text.characters.last, last.isWhitespace {
            text.characters.removeLast()
        }
        return text
    }

    private static func cleanedNotes(_ raw: String?) -> String {
        guard var text = raw?
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return "" }
        text = strippingMeetBoilerplate(text)
        while text.contains("\n\n\n") {
            text = text.replacingOccurrences(of: "\n\n\n", with: "\n\n")
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Google Calendar appends the Meet dial-in between two `~:~:` lines.
    private static func strippingMeetBoilerplate(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        let marks = lines.indices.filter { isMeetSeparator(lines[$0]) }
        if let first = marks.first, let last = marks.last, last > first {
            return (Array(lines[..<first]) + Array(lines[(last + 1)...])).joined(separator: "\n")
        }
        if let first = marks.first {
            return lines[..<first].joined(separator: "\n")
        }
        guard let start = text.range(of: "Join with Google Meet:") else { return text }
        let head = String(text[..<start.lowerBound])
        guard let end = text.range(of: "Please do not edit this section.", range: start.lowerBound..<text.endIndex) else {
            return head
        }
        return head + text[end.upperBound...]
    }

    private static func isMeetSeparator(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 8 else { return false }
        let allowed = CharacterSet(charactersIn: "-:~")
        guard trimmed.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return false }
        return trimmed.contains("~") && trimmed.contains(":")
    }

    private static func participantNames(_ event: EKEvent) -> [String] {
        var names: [String] = []
        var seen = Set<String>()
        func add(_ person: EKParticipant?) {
            guard let person, !person.isCurrentUser else { return }
            if person.participantType == .room || person.participantType == .resource { return }
            let name = displayName(person)
            guard !name.isEmpty, seen.insert(name.lowercased()).inserted else { return }
            names.append(name)
        }
        add(event.organizer)
        for person in event.attendees ?? [] { add(person) }
        return names
    }

    /// Addresses Slack can match to a user. Rooms and the signed-in person stay out.
    private static func participantEmails(_ event: EKEvent) -> [String] {
        var emails: [String] = []
        var seen = Set<String>()
        func add(_ person: EKParticipant?) {
            guard let person, !person.isCurrentUser else { return }
            if person.participantType == .room || person.participantType == .resource { return }
            guard let email = mailbox(person), seen.insert(email).inserted else { return }
            emails.append(email)
        }
        add(event.organizer)
        for person in event.attendees ?? [] { add(person) }
        return emails
    }

    private static func mailbox(_ person: EKParticipant) -> String? {
        guard person.url.scheme?.lowercased() == "mailto" else { return nil }
        let mail = person.url.absoluteString
            .replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
            .removingPercentEncoding?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        guard mail.contains("@"), mail.contains(".") else { return nil }
        return mail
    }

    private static func displayName(_ person: EKParticipant) -> String {
        let name = person.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !name.isEmpty { return name }
        guard person.url.scheme?.lowercased() == "mailto" else { return "" }
        let mail = person.url.absoluteString
            .replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
        return mail.removingPercentEncoding ?? mail
    }

    private static func meetingJoin(_ event: EKEvent) -> CalendarJoin? {
        if let url = event.url, let join = join(for: url) { return join }
        return urls(in: event.notes ?? "").compactMap(join(for:)).first
    }

    private static func join(for url: URL) -> CalendarJoin? {
        let host = url.host?.lowercased() ?? ""
        let icon: String
        if host == "meet.google.com" || host.hasSuffix(".meet.google.com") {
            icon = "GoogleMeet"
        } else if host == "zoom.us" || host.hasSuffix(".zoom.us")
                    || host == "zoom.com" || host.hasSuffix(".zoom.com")
                    || host.hasSuffix(".zoomgov.com") {
            icon = "Zoom"
        } else if host == "teams.microsoft.com" || host.hasSuffix(".teams.microsoft.com")
                    || host == "teams.live.com" || host == "teams.cloud.microsoft" {
            icon = "Teams"
        } else {
            return nil
        }
        return CalendarJoin(url: url, icon: icon)
    }

    private static func urls(in text: String) -> [URL] {
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return detector.matches(in: text, options: [], range: range).compactMap(\.url)
    }
}

/// Removes the Google Workspace sign-in this build no longer uses.
private enum RetiredGoogleSignIn {
    static func delete() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.thread.google.calendar",
        ]
        SecItemDelete(query as CFDictionary)
    }
}
