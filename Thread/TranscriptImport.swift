/*
 * Copyright (c) 2026, Salesforce, Inc.
 * SPDX-License-Identifier: Apache-2.0
 */

import Foundation

/// How a pasted transcript is lined up. The model only names this from the
/// opening. The parser then walks the whole paste.
enum TranscriptShape: String {
    case nameColon
    case timeName
    case nameThenWords
    case cues
    case prose
}

/// What the model is allowed to say about the opening. It never returns the words.
struct TranscriptRecipeHint {
    var shape: TranscriptShape?
    var title: String?
    var date: String?
    var dropTimestamps: Bool?
    var youNames: [String]
}

struct ImportTurn {
    var name: String
    var text: String
    var speaker: Speaker
}

struct ImportRow: Identifiable {
    let id: String
    let read: String
    let becomes: String
}

/// The reading shown in the chat. Chat replies edit this. Confirm files it.
struct ImportReview {
    var raw: String
    var shape: TranscriptShape
    var title: String?
    var dateText: String
    var date: Date
    var dropTimestamps: Bool
    var youNames: [String]
    var notYouNames: [String]
    /// Speaker names containing one of these are left out of the transcript.
    var dropNameContains: [String]
    var accountName: String
    var aliases: String
    var turns: [ImportTurn]
    var droppedStamps: Int
    var isProse: Bool
    var rows: [ImportRow]

    var needsTitle: Bool {
        let title = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return title.isEmpty
    }

    var lead: String {
        if needsTitle { return "What should this note be called?" }
        if isProse { return "This reads as notes. Confirm, or tell me the title." }
        return "Here's how I read it. Confirm, or tell me what to change."
    }

    /// Files the parsed turns. A writeup with no speaker lines becomes notes.
    func commit() -> ImportCommit? {
        let name = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return nil }
        if isProse {
            return ImportCommit(title: name, date: date, entries: [], notes: raw, spoken: "")
        }
        let start = date
        let entries = turns.enumerated().map { index, turn in
            TranscriptEntry(
                speaker: turn.speaker,
                text: turn.text,
                date: start,
                speakerName: turn.name,
                startedAt: start.addingTimeInterval(TimeInterval(index))
            )
        }
        let spoken = entries.map { entry -> String in
            if let who = entry.speakerName, !who.isEmpty { return "\(who): \(entry.text)" }
            return "\(entry.speaker.rawValue): \(entry.text)"
        }.joined(separator: "\n")
        return ImportCommit(title: name, date: date, entries: entries, notes: "", spoken: spoken)
    }

    /// A chat reply changes one row, or confirms. The words are parsed again.
    func applying(_ utterance: String) -> ImportApply {
        let text = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        guard !text.isEmpty else { return .updated(self, lead) }

        if lower == "keep the timestamps" || lower == "keep timestamps" {
            var copy = self
            copy.dropTimestamps = false
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        if lower == "drop the timestamps" || lower == "drop timestamps" {
            var copy = self
            copy.dropTimestamps = true
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        if lower.hasSuffix(" is not me") {
            let name = String(text.dropLast(" is not me".count))
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                var copy = self
                copy.notYouNames.append(name)
                copy.youNames.removeAll { TranscriptImport.namesMatch($0, name) }
                copy.rebuild()
                return .updated(copy, copy.lead)
            }
        }
        if lower.hasSuffix(" is me") {
            let name = String(text.dropLast(" is me".count))
                .trimmingCharacters(in: .whitespaces)
            if !name.isEmpty {
                var copy = self
                copy.youNames.append(name)
                copy.notYouNames.removeAll { TranscriptImport.namesMatch($0, name) }
                copy.rebuild()
                return .updated(copy, copy.lead)
            }
        }
        if let name = TranscriptImport.capture(text, prefixes: ["i am ", "i'm ", "im "]) {
            var copy = self
            copy.youNames.append(name)
            copy.notYouNames.removeAll { TranscriptImport.namesMatch($0, name) }
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        if let title = TranscriptImport.capture(text, prefixes: ["title is ", "title: ", "call it ", "name it "]) {
            var copy = self
            copy.title = String(title.prefix(120))
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        if let dateText = TranscriptImport.capture(text, prefixes: ["date is ", "date: "]) {
            var copy = self
            copy.dateText = dateText
            copy.date = TranscriptImport.parseDate(dateText) ?? copy.date
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        if TranscriptImport.confirms.contains(lower) {
            return .confirm
        }
        if needsTitle, !TranscriptImport.looksLikeRuleChange(lower) {
            var copy = self
            copy.title = String(text.prefix(120))
            copy.rebuild()
            return .updated(copy, copy.lead)
        }
        return .askModel
    }

    /// Applies a model revision. False when nothing in the reading changed.
    mutating func apply(_ revision: TranscriptRevision) -> Bool {
        var changed = false
        for raw in revision.dropNameContains {
            let phrase = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard phrase.count >= 3 else { continue }
            let known = dropNameContains.contains { $0.caseInsensitiveCompare(phrase) == .orderedSame }
            if !known {
                dropNameContains.append(phrase)
                changed = true
            }
        }
        for name in revision.youNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !youNames.contains(where: { TranscriptImport.namesMatch($0, trimmed) }) {
                youNames.append(trimmed)
                changed = true
            }
            let before = notYouNames.count
            notYouNames.removeAll { TranscriptImport.namesMatch($0, trimmed) }
            if notYouNames.count != before { changed = true }
        }
        for name in revision.notYouNames {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !notYouNames.contains(where: { TranscriptImport.namesMatch($0, trimmed) }) {
                notYouNames.append(trimmed)
                changed = true
            }
            let before = youNames.count
            youNames.removeAll { TranscriptImport.namesMatch($0, trimmed) }
            if youNames.count != before { changed = true }
        }
        if let title = revision.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            self.title = String(title.prefix(120))
            changed = true
        }
        if let drop = revision.dropTimestamps, drop != dropTimestamps {
            dropTimestamps = drop
            changed = true
        }
        if changed {
            let before = rows.map { $0.read + "|" + $0.becomes }
            rebuild()
            let after = rows.map { $0.read + "|" + $0.becomes }
            return before != after
        }
        return false
    }

    /// Words in the reply that already appear in a speaker name.
    func namePhrases(in utterance: String) -> [String] {
        let names = Set(turns.map(\.name))
        return TranscriptImport.contentWords(in: utterance).filter { word in
            names.contains { $0.range(of: word, options: .caseInsensitive) != nil }
        }
    }

    /// A few original lines that mention the reply, so the model can see the shape.
    func exampleLines(for utterance: String) -> String {
        let words = TranscriptImport.contentWords(in: utterance)
        guard !words.isEmpty else { return "" }
        var hits: [String] = []
        for line in raw.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            guard words.contains(where: { lower.contains($0) }) else { continue }
            hits.append(String(trimmed.prefix(180)))
            if hits.count == 8 { break }
        }
        return hits.joined(separator: "\n")
    }

    mutating func rebuild() {
        let parsed = TranscriptImport.parse(
            raw: raw,
            shape: shape,
            youNames: youNames,
            notYouNames: notYouNames,
            dropNameContains: dropNameContains,
            accountName: accountName,
            aliases: aliases
        )
        turns = parsed.turns
        droppedStamps = parsed.droppedStamps
        isProse = parsed.isProse
        rows = TranscriptImport.rows(
            title: title,
            dateText: dateText,
            dropTimestamps: dropTimestamps,
            droppedStamps: parsed.droppedStamps,
            ignored: parsed.ignored,
            turns: parsed.turns,
            isProse: parsed.isProse
        )
    }
}

enum ImportApply {
    case confirm
    case updated(ImportReview, String)
    /// The reply is not a set command. The model turns it into a parser rule.
    case askModel
}

/// A change to the parser. Empty fields leave the current reading alone.
struct TranscriptRevision {
    var dropNameContains: [String] = []
    var youNames: [String] = []
    var notYouNames: [String] = []
    var title: String?
    var dropTimestamps: Bool?
}

struct ImportCommit {
    var title: String
    var date: Date
    var entries: [TranscriptEntry]
    var notes: String
    var spoken: String
}

enum TranscriptImport {
    static let recipeInstructions = """
    You describe the shape of a pasted transcript from its opening only. \
    Do not rewrite, quote, or summarize the words. \
    Reply with one JSON object and nothing else: \
    {"shape":"nameColon","title":"","date":"","dropTimestamps":true,"youNames":[]} \
    shape is one of nameColon, timeName, nameThenWords, cues, prose. \
    nameColon means lines like "Name: words". \
    timeName means lines like "00:00:20 Name: words". \
    nameThenWords means the name is alone on a line and the words follow. \
    cues means subtitle cues with time ranges. \
    prose means there is no repeating speaker line. \
    title is the meeting name. Leave it empty when the opening has no meeting name. \
    Do not use a date as the title. Remove a trailing Transcript. \
    date is the meeting date as written in the opening, or empty. \
    youNames lists people in the opening who are the note-taker. \
    dropTimestamps is true when a timestamp is a chapter marker rather than words.
    """

    static let reviseInstructions = """
    You adjust the rules a transcript parser uses. You do not rewrite, quote, \
    or summarize the transcript. \
    Reply with one JSON object and nothing else: \
    {"dropNameContains":[],"youNames":[],"notYouNames":[],"title":"","dropTimestamps":null} \
    dropNameContains lists words or phrases. A speaker whose name contains one \
    is ignored, and that speaker's lines are left out. Use this when the user \
    wants a kind of line dropped, such as a presentation. \
    youNames are people who are the note-taker. notYouNames are people who are not. \
    title replaces the note title. Leave it empty to keep the current title. \
    dropTimestamps is true, false, or null. Null keeps the current choice. \
    Only fill a field the user asked to change.
    """

    static let confirms: Set<String> = [
        "confirm", "looks right", "looks good", "file it",
        "that's right", "thats right", "yes", "do it", "ok", "okay"
    ]

    /// The opening the model is allowed to see. The rest of the paste stays out.
    static func sample(of raw: String) -> String {
        let lines = raw.components(separatedBy: .newlines)
        let speakerStart = lines.firstIndex(where: { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return splitNameColon(trimmed) != nil || splitTimeName(trimmed) != nil
        }) ?? 0
        var chosen: [String] = Array(lines.prefix(6))
        let from = max(speakerStart, chosen.count)
        if from < lines.count {
            chosen.append(contentsOf: lines[from...].prefix(34))
        }
        if chosen.count > 40 { chosen = Array(chosen.prefix(40)) }
        return chosen.joined(separator: "\n")
    }

    static func hint(from modelText: String) -> TranscriptRecipeHint? {
        guard let start = modelText.firstIndex(of: "{"),
              let end = modelText.lastIndex(of: "}"),
              start <= end else { return nil }
        let slice = String(modelText[start...end])
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let shape = (object["shape"] as? String).flatMap(shape(named:))
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let date = (object["date"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = object["youNames"] as? [String] ?? []
        return TranscriptRecipeHint(
            shape: shape,
            title: title,
            date: date,
            dropTimestamps: object["dropTimestamps"] as? Bool,
            youNames: names
        )
    }

    /// Local reading of the whole paste, with the model's opening used for the title,
    /// the date, and the line shape when that shape actually finds turns.
    static func assemble(raw: String, accountName: String, aliases: String,
                         modelText: String?) -> ImportReview {
        let lines = raw.components(separatedBy: .newlines)
        let localShape = bestShape(in: lines)
        let hint = modelText.flatMap(hint(from:))
        var shape = localShape
        if let proposed = hint?.shape, proposed != .prose {
            let count = parse(raw: raw, shape: proposed, youNames: [], notYouNames: [],
                              dropNameContains: [], accountName: accountName, aliases: aliases).turns.count
            if count >= 2 { shape = proposed }
        }
        let header = headerFields(in: lines, shape: shape)
        let title = cleanTitle(hint?.title) ?? header.title
        let dateText = nonEmpty(hint?.date) ?? header.dateText ?? "Today"
        let youNames = hint?.youNames ?? []
        var review = ImportReview(
            raw: raw,
            shape: shape,
            title: title,
            dateText: dateText,
            date: parseDate(dateText) ?? Date(),
            dropTimestamps: hint?.dropTimestamps ?? true,
            youNames: youNames,
            notYouNames: [],
            dropNameContains: [],
            accountName: accountName,
            aliases: aliases,
            turns: [],
            droppedStamps: 0,
            isProse: shape == .prose,
            rows: []
        )
        review.rebuild()
        return review
    }

    static func parse(raw: String, shape: TranscriptShape, youNames: [String],
                      notYouNames: [String], dropNameContains: [String],
                      accountName: String, aliases: String) -> ParsedPaste {
        let lines = raw.components(separatedBy: .newlines)
        if shape == .prose || bestShape(in: lines) == .prose && shape == .prose {
            return ParsedPaste(turns: [], droppedStamps: 0, ignored: [], isProse: true)
        }
        let drafted: [DraftTurn]
        let dropped: Int
        switch shape {
        case .cues:
            let cues = parseCues(lines)
            drafted = cues.turns
            dropped = cues.dropped
        case .nameThenWords:
            let named = parseNameHeadings(lines)
            drafted = named.turns
            dropped = named.dropped
        case .timeName, .nameColon, .prose:
            let spoken = parseSpeakerLines(lines, shape: shape == .timeName ? .timeName : .nameColon)
            drafted = spoken.turns
            dropped = spoken.dropped
        }
        let usable = drafted.filter { !$0.text.isEmpty }
        if usable.count < 2 {
            return ParsedPaste(turns: [], droppedStamps: dropped, ignored: [], isProse: true)
        }
        var ignoredCounts: [String: Int] = [:]
        var kept: [DraftTurn] = []
        for draft in usable {
            if let phrase = dropPhrase(in: draft.name, phrases: dropNameContains) {
                ignoredCounts[phrase, default: 0] += 1
            } else {
                kept.append(draft)
            }
        }
        let turns = kept.map { draft in
            let you = isYou(draft.name, youNames: youNames, notYouNames: notYouNames,
                            accountName: accountName, aliases: aliases)
            return ImportTurn(name: draft.name, text: draft.text, speaker: you ? .you : .meeting)
        }
        let ignored = dropNameContains.compactMap { phrase -> (phrase: String, count: Int)? in
            guard let count = ignoredCounts[phrase], count > 0 else { return nil }
            return (phrase, count)
        }
        return ParsedPaste(turns: turns, droppedStamps: dropped, ignored: ignored, isProse: false)
    }

    static func rows(title: String?, dateText: String, dropTimestamps: Bool,
                     droppedStamps: Int, ignored: [(phrase: String, count: Int)],
                     turns: [ImportTurn], isProse: Bool) -> [ImportRow] {
        let titleValue = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let titleBecomes = titleValue.isEmpty ? "Missing" : titleValue
        if isProse {
            return [
                ImportRow(id: "kind", read: "This paste", becomes: "Notes"),
                ImportRow(id: "transcript", read: "Transcript", becomes: "Empty"),
                ImportRow(id: "title", read: "Title", becomes: titleBecomes),
                ImportRow(id: "date", read: "Date", becomes: dateText)
            ]
        }
        var rows = [
            ImportRow(id: "title", read: "Title", becomes: titleBecomes),
            ImportRow(id: "date", read: "Date", becomes: dateText)
        ]
        if droppedStamps > 0 {
            let kept = dropTimestamps ? "Dropped" : "Kept"
            rows.append(ImportRow(id: "stamps", read: "Chapter stamps", becomes: "\(kept) · \(droppedStamps)"))
        }
        for item in ignored {
            let turns = item.count == 1 ? "1 turn" : "\(item.count) turns"
            rows.append(ImportRow(id: "ignored-\(item.phrase)", read: "Ignored",
                                  becomes: "\(item.phrase) · \(turns)"))
        }
        var order: [String] = []
        var counts: [String: (you: Bool, count: Int)] = [:]
        for turn in turns {
            if counts[turn.name] == nil {
                order.append(turn.name)
                counts[turn.name] = (turn.speaker == .you, 0)
            }
            counts[turn.name]?.count += 1
            counts[turn.name]?.you = turn.speaker == .you
        }
        for name in order {
            guard let tally = counts[name] else { continue }
            let side = tally.you ? "You" : "Meeting"
            let turns = tally.count == 1 ? "1 turn" : "\(tally.count) turns"
            rows.append(ImportRow(id: "who-\(name)", read: name, becomes: "\(side) · \(turns)"))
        }
        return rows
    }

    static func capture(_ text: String, prefixes: [String]) -> String? {
        let lower = text.lowercased()
        for prefix in prefixes where lower.hasPrefix(prefix) {
            let rest = text.dropFirst(prefix.count).trimmingCharacters(in: .whitespacesAndNewlines)
            if !rest.isEmpty { return rest }
        }
        return nil
    }

    static func namesMatch(_ a: String, _ b: String) -> Bool {
        let left = normalize(a)
        let right = normalize(b)
        guard !left.isEmpty, !right.isEmpty else { return false }
        if left == right { return true }
        if right.hasPrefix(left + " ") || left.hasPrefix(right + " ") { return true }
        return false
    }

    static func parseDate(_ text: String) -> Date? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.caseInsensitiveCompare("Today") != .orderedSame else { return nil }
        let formats = ["MMM d, yyyy", "MMMM d, yyyy", "MMM d yyyy", "yyyy-MM-dd", "M/d/yyyy", "d MMM yyyy"]
        let parser = DateFormatter()
        for locale in [Locale(identifier: "en_US_POSIX"), Locale.current] {
            parser.locale = locale
            for format in formats {
                parser.dateFormat = format
                if let date = parser.date(from: trimmed) { return date }
            }
        }
        return nil
    }

    // MARK: - Line shapes

    private struct DraftTurn {
        var name: String
        var text: String
        var time: String?
    }

    struct ParsedPaste {
        var turns: [ImportTurn]
        var droppedStamps: Int
        var ignored: [(phrase: String, count: Int)]
        var isProse: Bool
    }

    static func revision(from modelText: String) -> TranscriptRevision? {
        guard let start = modelText.firstIndex(of: "{"),
              let end = modelText.lastIndex(of: "}"),
              start <= end else { return nil }
        let slice = String(modelText[start...end])
        guard let data = slice.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return TranscriptRevision(
            dropNameContains: object["dropNameContains"] as? [String] ?? [],
            youNames: object["youNames"] as? [String] ?? [],
            notYouNames: object["notYouNames"] as? [String] ?? [],
            title: object["title"] as? String,
            dropTimestamps: object["dropTimestamps"] as? Bool
        )
    }

    static func looksLikeRuleChange(_ lower: String) -> Bool {
        let markers = ["ignore", "drop", "skip", "remove", "not a speaker", "isn't a person", "is not a person"]
        return markers.contains { lower.contains($0) }
    }

    /// Words worth matching against a speaker name. Instructions such as "ignore" are left out.
    static func contentWords(in text: String) -> [String] {
        let skip: Set<String> = [
            "ignore", "drop", "skip", "remove", "please", "just", "those", "that", "this",
            "lines", "line", "speaker", "speakers", "from", "with", "dont", "don't",
            "transcript", "keep", "the", "and", "not", "them", "these", "their", "out"
        ]
        var seen: [String] = []
        for raw in text.lowercased().split(whereSeparator: { !$0.isLetter && $0 != "'" }) {
            let word = String(raw)
            guard word.count >= 4, !skip.contains(word) else { continue }
            if !seen.contains(word) { seen.append(word) }
        }
        return seen
    }

    private static func dropPhrase(in name: String, phrases: [String]) -> String? {
        let lower = name.lowercased()
        return phrases
            .sorted { $0.count > $1.count }
            .first { phrase in
                let needle = phrase.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return needle.count >= 3 && lower.contains(needle)
            }
    }

    private static func bestShape(in lines: [String]) -> TranscriptShape {
        let scores: [(TranscriptShape, Int)] = [
            (.cues, lines.filter { $0.contains("-->") }.count),
            (.timeName, lines.filter { splitTimeName($0.trimmingCharacters(in: .whitespaces)) != nil }.count),
            (.nameColon, lines.filter { splitNameColon($0.trimmingCharacters(in: .whitespaces)) != nil }.count),
            (.nameThenWords, nameHeadingScore(lines))
        ]
        let best = scores.max { $0.1 < $1.1 } ?? (.prose, 0)
        return best.1 >= 2 ? best.0 : .prose
    }

    private static func headerFields(in lines: [String], shape: TranscriptShape) -> (title: String?, dateText: String?) {
        let firstTurn = lines.firstIndex { line in
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return false }
            switch shape {
            case .timeName: return splitTimeName(trimmed) != nil
            case .nameColon: return splitNameColon(trimmed) != nil
            case .nameThenWords: return nameHeading(trimmed) != nil
            case .cues: return trimmed.contains("-->")
            case .prose: return false
            }
        } ?? min(lines.count, 8)
        var title: String?
        var dateText: String?
        for line in lines.prefix(firstTurn) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !isTimestamp(trimmed) else { continue }
            if dateText == nil, parseDate(trimmed) != nil {
                dateText = trimmed
                continue
            }
            if title == nil, let cleaned = cleanTitle(trimmed) {
                title = cleaned
            }
        }
        return (title, dateText)
    }

    private static func parseSpeakerLines(_ lines: [String], shape: TranscriptShape) -> (turns: [DraftTurn], dropped: Int) {
        var turns: [DraftTurn] = []
        var dropped = 0
        var started = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if isTimestamp(trimmed) {
                dropped += 1
                continue
            }
            if shape == .timeName, let timed = splitTimeName(trimmed) {
                dropped += 1
                started = true
                turns.append(DraftTurn(name: timed.name, text: timed.text, time: timed.time))
                continue
            }
            if let spoken = splitNameColon(trimmed) {
                started = true
                turns.append(DraftTurn(name: spoken.name, text: spoken.text, time: nil))
                continue
            }
            if started, !turns.isEmpty {
                turns[turns.count - 1].text += " " + trimmed
            }
        }
        return (turns, dropped)
    }

    private static func parseNameHeadings(_ lines: [String]) -> (turns: [DraftTurn], dropped: Int) {
        var turns: [DraftTurn] = []
        var dropped = 0
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if isTimestamp(trimmed) {
                dropped += 1
                continue
            }
            if let heading = nameHeading(trimmed) {
                if heading.time != nil { dropped += 1 }
                turns.append(DraftTurn(name: heading.name, text: "", time: heading.time))
                continue
            }
            if turns.isEmpty { continue }
            let joiner = turns[turns.count - 1].text.isEmpty ? "" : " "
            turns[turns.count - 1].text += joiner + trimmed
        }
        return (turns, dropped)
    }

    private static func parseCues(_ lines: [String]) -> (turns: [DraftTurn], dropped: Int) {
        var turns: [DraftTurn] = []
        var buffer: [String] = []
        var dropped = 0
        func flush() {
            let text = buffer.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            buffer = []
            guard !text.isEmpty else { return }
            if let spoken = splitNameColon(text) {
                turns.append(DraftTurn(name: spoken.name, text: spoken.text, time: nil))
            } else {
                turns.append(DraftTurn(name: "Speaker", text: text, time: nil))
            }
        }
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { flush(); continue }
            if trimmed.contains("-->") { dropped += 1; continue }
            if trimmed == "WEBVTT" || trimmed.allSatisfy(\.isNumber) { continue }
            buffer.append(trimmed)
        }
        flush()
        return (turns, dropped)
    }

    private static func nameHeadingScore(_ lines: [String]) -> Int {
        var score = 0
        var pending = false
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }
            if nameHeading(trimmed) != nil {
                pending = true
                continue
            }
            if pending, splitNameColon(trimmed) == nil, !isTimestamp(trimmed) {
                score += 1
                pending = false
            }
        }
        return score
    }

    private static func splitTimeName(_ line: String) -> (time: String, name: String, text: String)? {
        guard let split = splitTimePrefix(line), let spoken = splitNameColon(split.rest) else { return nil }
        return (split.time, spoken.name, spoken.text)
    }

    private static func splitTimePrefix(_ line: String) -> (time: String, rest: String)? {
        let parts = line.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
        guard parts.count == 2 else { return nil }
        let time = String(parts[0])
        guard isTimestamp(time) else { return nil }
        return (time, String(parts[1]))
    }

    private static func splitNameColon(_ line: String) -> (name: String, text: String)? {
        guard let index = line.firstIndex(of: ":") else { return nil }
        let name = line[..<index].trimmingCharacters(in: .whitespaces)
        let text = line[line.index(after: index)...].trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, isSpeakerName(name) else { return nil }
        return (name, text)
    }

    private static func nameHeading(_ line: String) -> (name: String, time: String?)? {
        if let split = splitTimePrefix(line), isSpeakerName(split.rest), !split.rest.contains(":") {
            return (split.rest, split.time)
        }
        if isSpeakerName(line), !line.contains(":") { return (line, nil) }
        return nil
    }

    private static func isSpeakerName(_ name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= 2, trimmed.count <= 40 else { return false }
        if isTimestamp(trimmed) || trimmed.contains(":") || trimmed.contains(",") { return false }
        let words = trimmed.split(separator: " ")
        guard (1...4).contains(words.count) else { return false }
        guard trimmed.contains(where: \.isLetter) else { return false }
        for word in words {
            guard let first = word.first, first.isUppercase || first.isNumber else { return false }
        }
        return true
    }

    private static func isTimestamp(_ text: String) -> Bool {
        let parts = text.split(separator: ":")
        guard parts.count == 2 || parts.count == 3 else { return false }
        return parts.allSatisfy { part in
            let head = part.split(separator: ".").first.map(String.init) ?? String(part)
            return !head.isEmpty && head.allSatisfy(\.isNumber)
        }
    }

    private static func cleanTitle(_ raw: String?) -> String? {
        guard var title = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        let suffixes = [" - Transcript", " – Transcript", " — Transcript", " - transcript", ": Transcript"]
        for suffix in suffixes where title.lowercased().hasSuffix(suffix.lowercased()) {
            title = String(title.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        }
        if title.lowercased() == "transcript" { return nil }
        if parseDate(title) != nil || isTimestamp(title) { return nil }
        return title.isEmpty ? nil : title
    }

    private static func shape(named raw: String) -> TranscriptShape? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "namecolon", "name", "name-colon": return .nameColon
        case "timename", "time": return .timeName
        case "namethenwords", "nameline": return .nameThenWords
        case "cues", "srt", "vtt": return .cues
        case "prose", "notes": return .prose
        default: return nil
        }
    }

    private static func nonEmpty(_ text: String?) -> String? {
        let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func isYou(_ name: String, youNames: [String], notYouNames: [String],
                              accountName: String, aliases: String) -> Bool {
        if notYouNames.contains(where: { namesMatch($0, name) }) { return false }
        if youNames.contains(where: { namesMatch($0, name) }) { return true }
        if namesMatch(accountName, name) { return true }
        let parts = aliases.split { $0 == "," || $0.isNewline }
        return parts.contains { namesMatch(String($0), name) }
    }

    private static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }
}
