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
import FoundationModels

/// Personal tasks. A meeting can create a task, and a later
/// meeting attaches to that task instead of writing a second checkbox.
@MainActor
final class PersonalTaskLibrary: ObservableObject {
    static let shared = PersonalTaskLibrary()

    static let defaultInstruction = """
    Only create a task when I commit to it, or someone asks me directly.
    Write the title as an imperative, with no owner name.
    Do not create tasks for other people.
    Skip availability, small talk, and discussion that has no follow-up.
    """

    @Published var instruction: String
    @Published private(set) var tasks: [PersonalTask]
    @Published private(set) var dismissals: [PersonalDismissal]
    @Published private(set) var added: [PersonalExample]
    @Published private(set) var insights: [PersonalInsight]
    @Published var updatingInstruction = false
    @Published var updateFailed = false

    private let fileURL: URL
    /// Learns one action at a time, so two quick edits do not rewrite the prompt from a stale list.
    private var learnChain: Task<Void, Never>?

    private init() {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent(AppEnvironment.applicationSupportDirectoryName, isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        fileURL = base.appendingPathComponent("personal-tasks.json")
        let snapshot = Self.load(fileURL)
        instruction = snapshot.instruction
        tasks = snapshot.tasks
        dismissals = snapshot.dismissals
        added = snapshot.added
        insights = snapshot.insights
    }

    func seedInstructionIfEmpty() {
        guard instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        instruction = Self.defaultInstruction
        save()
    }

    func save() {
        let snapshot = Snapshot(instruction: instruction, tasks: tasks, dismissals: dismissals, added: added, insights: insights)
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    /// Reason and quote for the info popover. Nil when this checkbox has no record.
    func explanationParts(for task: TaskItem, in note: URL) -> (reason: String, quote: String)? {
        guard let stored = find(task, in: note) else { return nil }
        let reason = stored.reason.trimmingCharacters(in: .whitespacesAndNewlines)
        let quote = stored.quote.trimmingCharacters(in: .whitespacesAndNewlines)
        if reason.isEmpty && quote.isEmpty { return nil }
        return (reason, quote)
    }

    /// The line shown from the info icon. Nil when this checkbox has no record.
    func explanation(for task: TaskItem, in note: URL) -> String? {
        guard let parts = explanationParts(for: task, in: note) else { return nil }
        if parts.quote.isEmpty || parts.reason.localizedCaseInsensitiveContains(parts.quote) {
            return parts.reason.isEmpty ? parts.quote : parts.reason
        }
        if parts.reason.isEmpty { return "\"\(parts.quote)\"" }
        return "\(parts.reason) \"\(parts.quote)\""
    }

    func setDone(_ done: Bool, task: TaskItem, in note: URL) {
        guard var stored = find(task, in: note) else { return }
        stored.status = done ? .done : .open
        stored.completedAt = done ? Date() : nil
        replace(stored)
        save()
    }

    /// A task the user typed. The transcript around it becomes an insight. The prompt waits for Update prompt.
    func noteAdded(_ title: String, in note: URL, store: SessionStore) {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        enqueueLearn {
            await self.incorporate(action: .added, title: trimmed, note: note, store: store)
        }
    }

    /// The X. A personal task stays dropped so a later meeting does not create
    /// it again. Removing it writes an insight. The prompt waits for Update prompt.
    func dismiss(task: TaskItem, in note: URL, store: SessionStore) {
        if var stored = find(task, in: note) {
            stored.status = .dropped
            replace(stored)
            save()
        }
        let title = task.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return }
        enqueueLearn {
            await self.incorporate(action: .removed, title: title, note: note, store: store)
        }
    }

    /// Drops one insight. The prompt stays until Update prompt.
    func removeInsight(_ id: UUID) {
        insights.removeAll { $0.id == id }
        save()
    }

    /// Rewrites the task instruction from the insights currently listed.
    func updatePrompt() {
        enqueueLearn {
            self.updatingInstruction = true
            self.updateFailed = false
            defer { self.updatingInstruction = false }
            await self.rewriteInstruction()
            self.save()
        }
    }

    private func enqueueLearn(_ work: @escaping @MainActor () async -> Void) {
        let previous = learnChain
        learnChain = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    private func incorporate(action: PersonalInsight.Action, title: String, note: URL, store: SessionStore) async {
        let source = PersonalTasks.chunksAround(store.rawTranscript(of: note), title: title)
        let sentence = await PersonalModel.insight(action: action, title: title, source: source)
            ?? Self.fallbackInsight(action: action, title: title)
        let incoming = PersonalInsight(
            id: UUID(),
            text: sentence,
            action: action,
            title: title,
            source: source,
            notePath: note.path,
            createdAt: Date()
        )
        if let rival = await conflictingInsight(with: incoming) {
            switch await PersonalModel.prevail(
                kept: rival,
                keptSource: sourceText(rival, store: store),
                incoming: incoming,
                incomingSource: source
            ) {
            case .kept:
                break
            case .incoming:
                insights.removeAll { $0.id == rival.id }
                insights.append(incoming)
            case nil:
                insights.append(incoming)
            }
        } else if !insights.contains(where: { $0.action == incoming.action && PersonalTasks.same($0.text, incoming.text) }) {
            insights.append(incoming)
        }
        save()
    }

    /// An existing insight that tells the extractor the opposite of this one.
    private func conflictingInsight(with incoming: PersonalInsight) async -> PersonalInsight? {
        let others = insights.filter { $0.id != incoming.id }
        guard !others.isEmpty else { return nil }
        let numbered = others.enumerated().map { index, item in
            "\(index + 1). [\(item.action.rawValue)] \(item.text)"
        }.joined(separator: "\n")
        let answer = await PersonalModel.plain(
            instructions: """
            Decide whether the new insight conflicts with one already kept. \
            A conflict means they give opposite instructions about the same kind of line. \
            Two insights can both stay when they are about different work. \
            Return only the number of the conflicting insight, or 0.
            """,
            prompt: """
            New insight [\(incoming.action.rawValue)]: \(incoming.text)

            Kept:
            \(numbered)
            """,
            maxTokens: 20
        )
        guard let number = Self.firstInteger(in: answer ?? ""), number >= 1, number <= others.count else { return nil }
        return others[number - 1]
    }

    private func sourceText(_ insight: PersonalInsight, store: SessionStore) -> String {
        let live = PersonalTasks.chunksAround(store.rawTranscript(of: URL(fileURLWithPath: insight.notePath)), title: insight.title)
        return live.isEmpty ? insight.source : live
    }

    /// Rewrites the whole instruction from the insights still on the list.
    private func rewriteInstruction() async {
        guard !insights.isEmpty else {
            instruction = Self.defaultInstruction
            updateFailed = false
            return
        }
        let lines = insights.enumerated().map { index, item in
            "\(index + 1). [\(item.action.rawValue)] \(item.text)"
        }.joined(separator: "\n")
        let revised = await PersonalModel.plain(
            instructions: """
            Turn these insights into extra rules for a personal task extractor. \
            Do not repeat the default rules. \
            One insight becomes one sentence. \
            Keep each rule general: no product, project, or document name from the example. \
            One insight must not ban or require a whole kind of work. \
            Return only those sentences. No title.
            """,
            prompt: """
            Insights:
            \(lines)
            """,
            maxTokens: 500
        )
        var extra = revised?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if extra.lowercased().hasPrefix("instruction:") {
            extra = String(extra.dropFirst("instruction:".count))
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if extra.isEmpty {
            extra = insights.map(\.text).joined(separator: "\n")
            updateFailed = true
        } else {
            updateFailed = false
        }
        instruction = Self.defaultInstruction + "\n\n" + extra
    }

    private static func fallbackInsight(action: PersonalInsight.Action, title: String) -> String {
        switch action {
        case .added:
            return "When I write a task like \"\(title)\", keep that kind of follow-up."
        case .removed:
            return "When I remove a task like \"\(title)\", do not create that task from a similar line."
        }
    }

    private static func firstInteger(in text: String) -> Int? {
        let digits = text.split(whereSeparator: { !$0.isNumber })
        return digits.first.flatMap { Int($0) }
    }

    /// Tasks for this note after the meeting. Checkboxes already here stay.
    /// A commitment that matches an open or dropped task elsewhere is not added again.
    func checklist(existing: [TaskItem], transcript: String, noteURL: URL, store: SessionStore) async -> [TaskItem] {
        let body = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return existing }
        let names = PersonalTasks.names()
        let written = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        let guide = String((written.isEmpty ? Self.defaultInstruction : written).prefix(1200))
        var found: [PersonalCandidate] = []
        for chunk in PersonalTasks.chunks(body) {
            let excerpt = PersonalTasks.excerpt(chunk, names: names)
            guard !excerpt.isEmpty else { continue }
            found.append(contentsOf: await PersonalModel.extract(excerpt: excerpt, instruction: guide, names: names))
        }
        let candidates = PersonalTasks.dedupe(found)
        guard !candidates.isEmpty else { return existing }

        let known = knownTasks(existing: existing, noteURL: noteURL, store: store)
        let plan = await PersonalModel.plan(candidates: candidates, known: known)
        return apply(plan, existing: existing, noteURL: noteURL, store: store)
    }

    private func knownTasks(existing: [TaskItem], noteURL: URL, store: SessionStore) -> [KnownTask] {
        var known: [KnownTask] = []
        for task in tasks where task.status == .open || task.status == .dropped {
            known.append(KnownTask(
                libraryID: task.id,
                title: task.title,
                notePath: task.notePath,
                status: task.status
            ))
        }
        func consider(_ item: TaskItem, path: String) {
            guard !item.done else { return }
            if let id = item.personalID, known.contains(where: { $0.libraryID == id }) { return }
            if known.contains(where: { PersonalTasks.same($0.title, item.text) }) { return }
            known.append(KnownTask(libraryID: item.personalID, title: item.text, notePath: path, status: .open))
        }
        for item in existing { consider(item, path: noteURL.path) }
        for group in store.groups {
            for file in group.files where !file.isSeriesDocument && file.url.path != noteURL.path {
                for item in store.loadTasks(file.url) {
                    consider(item, path: file.url.path)
                }
            }
        }
        return known
    }

    private func apply(_ plan: PersonalPlan, existing: [TaskItem], noteURL: URL, store: SessionStore) -> [TaskItem] {
        var result = existing
        var stamps: [String: [(text: String, id: UUID)]] = [:]
        var removals: [String: [String]] = [:]

        func queueStamp(path: String, text: String, id: UUID) {
            stamps[path, default: []].append((text, id))
        }
        func queueRemoval(path: String, text: String) {
            removals[path, default: []].append(text)
        }

        for (candidate, known) in plan.attach {
            let id = adopt(candidate, known: known, noteURL: noteURL)
            queueStamp(path: known.notePath, text: known.title, id: id)
        }
        for known in plan.cancel {
            // A checkbox already on this note, including one typed mid-call, stays.
            if known.notePath == noteURL.path,
               existing.contains(where: { PersonalTasks.same($0.text, known.title) }) {
                continue
            }
            if let id = known.libraryID, var stored = tasks.first(where: { $0.id == id }) {
                stored.status = .dropped
                replace(stored)
            } else {
                let id = UUID()
                tasks.append(PersonalTask(
                    id: id,
                    title: known.title,
                    status: .dropped,
                    reason: "",
                    quote: "",
                    notePath: known.notePath,
                    sources: [],
                    createdAt: Date(),
                    completedAt: nil
                ))
            }
            queueRemoval(path: known.notePath, text: known.title)
        }
        for candidate in plan.create {
            let id = UUID()
            let now = Date()
            tasks.append(PersonalTask(
                id: id,
                title: candidate.title,
                status: .open,
                reason: candidate.reason,
                quote: candidate.quote,
                notePath: noteURL.path,
                sources: [PersonalSource(notePath: noteURL.path, quote: candidate.quote, at: now)],
                createdAt: now,
                completedAt: nil
            ))
            if !result.contains(where: { PersonalTasks.same($0.text, candidate.title) }) {
                result.append(TaskItem(text: candidate.title, done: false, personalID: id))
            } else {
                queueStamp(path: noteURL.path, text: candidate.title, id: id)
            }
        }

        if let here = removals[noteURL.path] {
            result.removeAll { item in here.contains { PersonalTasks.same($0, item.text) } }
        }
        if let here = stamps[noteURL.path] {
            for index in result.indices {
                guard result[index].personalID == nil,
                      let stamp = here.first(where: { PersonalTasks.same($0.text, result[index].text) }) else { continue }
                result[index].personalID = stamp.id
            }
        }
        writeOtherNotes(stamps: stamps, removals: removals, current: noteURL, store: store)
        save()
        return result
    }

    private func adopt(_ candidate: PersonalCandidate, known: KnownTask, noteURL: URL) -> UUID {
        let now = Date()
        if let id = known.libraryID, var stored = tasks.first(where: { $0.id == id }) {
            if !candidate.quote.isEmpty,
               !stored.sources.contains(where: { $0.quote == candidate.quote && $0.notePath == noteURL.path }) {
                stored.sources.append(PersonalSource(notePath: noteURL.path, quote: candidate.quote, at: now))
            }
            if stored.reason.isEmpty { stored.reason = candidate.reason }
            if stored.quote.isEmpty { stored.quote = candidate.quote }
            replace(stored)
            return id
        }
        if let existing = tasks.first(where: {
            $0.notePath == known.notePath && PersonalTasks.same($0.title, known.title)
        }) {
            return adopt(candidate, known: KnownTask(
                libraryID: existing.id,
                title: existing.title,
                notePath: existing.notePath,
                status: existing.status
            ), noteURL: noteURL)
        }
        let id = UUID()
        tasks.append(PersonalTask(
            id: id,
            title: known.title,
            status: known.status,
            reason: candidate.reason,
            quote: candidate.quote,
            notePath: known.notePath,
            sources: [PersonalSource(notePath: noteURL.path, quote: candidate.quote, at: now)],
            createdAt: now,
            completedAt: nil
        ))
        return id
    }

    private func writeOtherNotes(stamps: [String: [(text: String, id: UUID)]],
                                 removals: [String: [String]],
                                 current: URL,
                                 store: SessionStore) {
        var paths = Set(stamps.keys)
        paths.formUnion(removals.keys)
        paths.remove(current.path)
        for path in paths {
            let url = URL(fileURLWithPath: path)
            var items = store.loadTasks(url)
            if let gone = removals[path] {
                items.removeAll { item in gone.contains { PersonalTasks.same($0, item.text) } }
            }
            if let marks = stamps[path] {
                for index in items.indices {
                    guard items[index].personalID == nil,
                          let mark = marks.first(where: { PersonalTasks.same($0.text, items[index].text) }) else { continue }
                    items[index].personalID = mark.id
                }
            }
            store.saveTasks(url, tasks: items)
        }
    }

    private func find(_ task: TaskItem, in note: URL) -> PersonalTask? {
        if let id = task.personalID, let stored = tasks.first(where: { $0.id == id }) { return stored }
        return tasks.first { $0.notePath == note.path && PersonalTasks.same($0.title, task.text) }
    }

    private func replace(_ stored: PersonalTask) {
        guard let index = tasks.firstIndex(where: { $0.id == stored.id }) else { return }
        tasks[index] = stored
    }

    private static func load(_ url: URL) -> Snapshot {
        guard let data = try? Data(contentsOf: url),
              let snapshot = try? JSONDecoder().decode(Snapshot.self, from: data) else {
            return Snapshot(instruction: "", tasks: [], dismissals: [], added: [], insights: [])
        }
        return snapshot
    }
}

enum InsightWinner { case kept, incoming }

struct PersonalInsight: Codable, Identifiable, Equatable {
    var id: UUID
    var text: String
    enum Action: String, Codable { case added, removed }
    var action: Action
    var title: String
    /// Transcript chunks this insight was written from. A conflict reads these again.
    var source: String
    var notePath: String
    var createdAt: Date
}

struct PersonalTask: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    enum Status: String, Codable { case open, done, dropped }
    var status: Status
    var reason: String
    var quote: String
    var notePath: String
    var sources: [PersonalSource]
    var createdAt: Date
    var completedAt: Date?
}

struct PersonalSource: Codable, Equatable {
    var notePath: String
    var quote: String
    var at: Date
}

struct PersonalDismissal: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var reason: String
    var createdAt: Date
    var folded: Bool
}

struct PersonalExample: Codable, Identifiable, Equatable {
    var id: UUID
    var title: String
    var createdAt: Date
    var folded: Bool
}

private struct Snapshot: Codable {
    var instruction: String
    var tasks: [PersonalTask]
    var dismissals: [PersonalDismissal]
    var added: [PersonalExample]
    var insights: [PersonalInsight]

    private enum CodingKeys: String, CodingKey {
        case instruction, tasks, dismissals, added, insights
    }

    init(instruction: String, tasks: [PersonalTask], dismissals: [PersonalDismissal], added: [PersonalExample], insights: [PersonalInsight]) {
        self.instruction = instruction
        self.tasks = tasks
        self.dismissals = dismissals
        self.added = added
        self.insights = insights
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        instruction = try container.decodeIfPresent(String.self, forKey: .instruction) ?? ""
        tasks = try container.decodeIfPresent([PersonalTask].self, forKey: .tasks) ?? []
        dismissals = try container.decodeIfPresent([PersonalDismissal].self, forKey: .dismissals) ?? []
        added = try container.decodeIfPresent([PersonalExample].self, forKey: .added) ?? []
        insights = try container.decodeIfPresent([PersonalInsight].self, forKey: .insights) ?? []
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(instruction, forKey: .instruction)
        try container.encode(tasks, forKey: .tasks)
        try container.encode(dismissals, forKey: .dismissals)
        try container.encode(added, forKey: .added)
        try container.encode(insights, forKey: .insights)
    }
}

private struct KnownTask {
    var libraryID: UUID?
    var title: String
    var notePath: String
    var status: PersonalTask.Status
}

private struct PersonalCandidate {
    var title: String
    var reason: String
    var quote: String
}

private struct PersonalPlan {
    var create: [PersonalCandidate] = []
    var attach: [(PersonalCandidate, KnownTask)] = []
    var cancel: [KnownTask] = []
}

/// Info control for a personal task. Hidden when the checkbox has no record.
struct PersonalTaskInfoButton: View {
    let note: URL
    let task: TaskItem
    @ObservedObject private var library = PersonalTaskLibrary.shared
    @State private var open = false

    var body: some View {
        if let text = library.explanation(for: task, in: note) {
            Button {
                open.toggle()
            } label: {
                Image(systemName: open ? "info.circle.fill" : "info.circle")
                    .font(.system(size: 12))
                    .foregroundStyle(.tertiary)
            }
            .buttonStyle(.plain)
            .help("Why this task")
            .accessibilityLabel("Why this task")
            .popover(isPresented: $open, arrowEdge: .bottom) {
                let parts = library.explanationParts(for: task, in: note)
                VStack(alignment: .leading, spacing: 8) {
                    if let reason = parts?.reason, !reason.isEmpty {
                        Text(reason)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let quote = parts?.quote, !quote.isEmpty {
                        Text("“\(quote)”")
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .font(.system(size: 12))
                .multilineTextAlignment(.leading)
                .frame(width: 260, alignment: .leading)
                .padding(12)
            }
        }
    }
}

private enum PersonalTasks {
    static func names() -> [String] {
        let raw = UserDefaults.standard.string(forKey: AppSettings.yourNamesKey) ?? ""
        return raw.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
    }

    static func same(_ a: String, _ b: String) -> Bool {
        let x = norm(a)
        let y = norm(b)
        guard !x.isEmpty, !y.isEmpty else { return false }
        if x == y { return true }
        let short = x.count <= y.count ? x : y
        let long = x.count <= y.count ? y : x
        guard short.count >= 12 else { return false }
        return long.contains(short)
    }

    static func chunks(_ transcript: String, limit: Int = 4000) -> [String] {
        let lines = transcript.components(separatedBy: "\n")
        var chunks: [String] = []
        var current: [String] = []
        var size = 0
        for line in lines {
            let add = line.count + 1
            if size + add > limit, !current.isEmpty {
                chunks.append(current.joined(separator: "\n"))
                current = Array(current.suffix(3))
                size = current.joined(separator: "\n").count
            }
            current.append(line)
            size += add
        }
        if current.contains(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }) {
            chunks.append(current.joined(separator: "\n"))
        }
        return chunks
    }

    /// The chunks that mention the task, so an insight is written from the action and not the whole meeting.
    static func chunksAround(_ transcript: String, title: String) -> String {
        let body = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { return "" }
        let pieces = chunks(body)
        let words = title.lowercased().split(separator: " ").map(String.init).filter { $0.count > 3 }
        let hits = pieces.filter { chunk in
            let lower = chunk.lowercased()
            return words.contains { lower.contains($0) }
        }
        let chosen = hits.isEmpty ? Array(pieces.suffix(1)) : Array(hits.prefix(2))
        return String(chosen.joined(separator: "\n\n").prefix(4000))
    }

    /// Lines that are the user's to act on, plus the line before each one so
    /// "I will send it" still has what "it" refers to.
    static func excerpt(_ chunk: String, names: [String]) -> String {
        let lines = chunk.components(separatedBy: "\n")
        var keep = Set<Int>()
        for (index, line) in lines.enumerated() {
            guard let parts = parts(of: line) else { continue }
            let mine = isUser(parts.speaker, names: names) && isCommitment(parts.text)
            let asked = !isUser(parts.speaker, names: names) && isDirectAsk(parts.text, names: names)
            guard mine || asked else { continue }
            if index > 0 { keep.insert(index - 1) }
            keep.insert(index)
        }
        return keep.sorted().map { lines[$0] }.joined(separator: "\n")
    }

    static func dedupe(_ items: [PersonalCandidate]) -> [PersonalCandidate] {
        var kept: [PersonalCandidate] = []
        for item in items.sorted(by: { $0.title.count > $1.title.count }) {
            if kept.contains(where: { same($0.title, item.title) }) { continue }
            kept.append(item)
        }
        return kept
    }

    private static func norm(_ text: String) -> String {
        let scalars = text.lowercased().unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar) ? Character(scalar) : " "
        }
        return String(scalars).split(separator: " ").joined(separator: " ")
    }

    private static func parts(of line: String) -> (speaker: String, text: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let speaker = line[..<colon].trimmingCharacters(in: .whitespaces)
        let text = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        guard !speaker.isEmpty, !text.isEmpty, speaker.count < 80 else { return nil }
        return (speaker, text)
    }

    private static func isUser(_ speaker: String, names: [String]) -> Bool {
        let label = speaker.trimmingCharacters(in: .whitespacesAndNewlines)
        if label.caseInsensitiveCompare("You") == .orderedSame { return true }
        return names.contains { label.caseInsensitiveCompare($0) == .orderedSame }
    }

    private static func isCommitment(_ text: String) -> Bool {
        let lower = text.lowercased()
        let availability = [
            "i will be out", "i'll be out", "i will be off", "i'll be off",
            "i will be there", "i'll be there", "i will be late", "i'll be late",
        ]
        if availability.contains(where: { lower.contains($0) }) { return false }
        let cues = ["i'll ", "i’ll ", "i will ", "let me ", "i need to ", "i should ",
                    "i'm going to ", "i’m going to ", "i am going to ", "i can send ",
                    "i can take ", "i can do ", "i'll take ", "i’ll take "]
        if cues.contains(where: { lower.contains($0) }) { return true }
        return lower.hasPrefix("i'll") || lower.hasPrefix("i’ll") || lower.hasPrefix("i will")
    }

    private static func isDirectAsk(_ text: String, names: [String]) -> Bool {
        let lower = text.lowercased()
        let addressed = names.contains { name in
            let n = name.lowercased()
            guard lower.contains(n) else { return false }
            return lower.contains("\(n),") || lower.contains("\(n) can") || lower.contains("\(n) could")
                || lower.contains("\(n) please") || lower.contains("ask \(n)")
        }
        guard addressed else { return false }
        let cues = ["can you", "could you", "would you", "please", "need you", "want you"]
        return cues.contains(where: { lower.contains($0) }) || lower.contains(",")
    }
}

@Generable
private struct PersonalExtractedItem {
    @Guide(description: "Imperative task title, with no owner name.")
    var task: String
    @Guide(description: "One sentence for why this task belongs to the note-taker.")
    var reason: String
    @Guide(description: "A short verbatim quote from the lines.")
    var quote: String
}

@Generable
private struct PersonalExtractedBatch {
    @Guide(description: "Personal tasks found in these lines. Empty when there are none.")
    var items: [PersonalExtractedItem]
}

@Generable
private struct PersonalMatchItem {
    @Guide(description: "Candidate number, starting at 1.")
    var candidate: Int
    @Guide(description: "Existing task number, starting at 1. Use 0 when the candidate is new work.")
    var existing: Int
    @Guide(description: "True only when the candidate cancels that existing task.")
    var cancels: Bool
}

@Generable
private struct PersonalMatchBatch {
    @Guide(description: "One match for each candidate.")
    var matches: [PersonalMatchItem]
}

private struct PersonalExtractedJSON: Decodable {
    struct Item: Decodable {
        var task: String
        var reason: String
        var quote: String
    }
    var items: [Item]
}

private struct PersonalMatchJSON: Decodable {
    struct Item: Decodable {
        var candidate: Int
        var existing: Int
        var cancels: Bool
    }
    var matches: [Item]
}

private enum PersonalModel {
    static func extract(excerpt: String, instruction: String, names: [String]) async -> [PersonalCandidate] {
        let nameLine = names.isEmpty ? "(none)" : names.joined(separator: ", ")
        let instructions = """
        Extract the note-taker's personal tasks from the lines. \
        The lines are already limited to their commitments and direct asks. \
        Return a task only for a concrete follow-up. \
        Use the instruction. Do not invent a task that is not in the lines. \
        The quote must be copied from the lines. Return an empty list when nothing qualifies.
        """
        let prompt = """
        Instruction:
        \(instruction)

        Names for the note-taker:
        \(nameLine)

        Lines:
        \(excerpt)
        """
        let rows: [(String, String, String)]
        if LLMRouting.usesCloud {
            guard let data = try? await CloudLLM.completeJSON(
                key: LLMRouting.apiKey,
                instructions: instructions,
                prompt: prompt,
                schemaName: "personal_tasks",
                schema: itemSchema,
                maxTokens: 500
            ), let decoded = try? JSONDecoder().decode(PersonalExtractedJSON.self, from: data) else {
                return []
            }
            rows = decoded.items.map { ($0.task, $0.reason, $0.quote) }
        } else {
            let session = LanguageModelSession(instructions: instructions)
            let options = GenerationOptions(maximumResponseTokens: 400)
            guard let response = try? await session.respond(
                to: prompt,
                generating: PersonalExtractedBatch.self,
                options: options
            ) else { return [] }
            rows = response.content.items.map { ($0.task, $0.reason, $0.quote) }
        }
        let haystack = excerpt.lowercased()
        var items: [PersonalCandidate] = []
        for row in rows {
            let title = clamp(row.0, max: 140)
            var quote = clamp(row.2, max: 200)
            let reason = clamp(row.1, max: 240)
            guard !title.isEmpty else { continue }
            if quote.isEmpty || !haystack.contains(quote.lowercased()) {
                quote = excerpt.components(separatedBy: "\n").first { line in
                    line.lowercased().contains(title.lowercased().prefix(24))
                } ?? ""
                quote = clamp(quote, max: 200)
            }
            guard !quote.isEmpty, haystack.contains(quote.lowercased()) else { continue }
            items.append(PersonalCandidate(title: title, reason: reason, quote: quote))
        }
        return items
    }

    static func plan(candidates: [PersonalCandidate], known: [KnownTask]) async -> PersonalPlan {
        var plan = PersonalPlan()
        var uncertain: [PersonalCandidate] = []
        for candidate in candidates {
            if let match = known.first(where: { PersonalTasks.same($0.title, candidate.title) }) {
                plan.attach.append((candidate, match))
            } else {
                uncertain.append(candidate)
            }
        }
        guard !uncertain.isEmpty else { return plan }
        guard !known.isEmpty else {
            plan.create = uncertain
            return plan
        }
        let decisions = await match(candidates: uncertain, known: known)
        for (index, candidate) in uncertain.enumerated() {
            let decision = decisions.first { $0.candidate == index + 1 }
            let existing = decision?.existing ?? 0
            if existing >= 1, existing <= known.count {
                let task = known[existing - 1]
                if decision?.cancels == true {
                    if !plan.cancel.contains(where: { $0.notePath == task.notePath && PersonalTasks.same($0.title, task.title) }) {
                        plan.cancel.append(task)
                    }
                } else if !plan.attach.contains(where: { PersonalTasks.same($0.1.title, task.title) && $0.1.notePath == task.notePath }) {
                    plan.attach.append((candidate, task))
                }
            } else {
                plan.create.append(candidate)
            }
        }
        return plan
    }

    static func insight(action: PersonalInsight.Action, title: String, source: String) async -> String? {
        let verb = action == .added ? "added" : "removed"
        let aim = action == .added
            ? "Say when this kind of line should become a task."
            : "Say when this kind of line should not become a task."
        let text = await plain(
            instructions: """
            Write one insight for a personal task extractor. \
            \(aim) \
            Name the kind of action. Do not name the product, project, person, or document from this example. \
            One example must not ban or require a whole kind of work. \
            Return one sentence and nothing else.
            """,
            prompt: """
            The user \(verb) this task: \(title)

            Transcript:
            \(source.isEmpty ? "(no transcript)" : source)
            """,
            maxTokens: 120
        )
        guard let text else { return nil }
        let line = text.components(separatedBy: "\n").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return line.isEmpty ? nil : String(line.prefix(280))
    }

    /// Which insight the transcripts still support. Nil when the answer is not A or B, so both stay.
    static func prevail(kept: PersonalInsight, keptSource: String, incoming: PersonalInsight, incomingSource: String) async -> InsightWinner? {
        let answer = await plain(
            instructions: """
            Two insights conflict. Read their transcripts and decide which one the extractor should keep. \
            Return only A or B.
            """,
            prompt: """
            A. [\(kept.action.rawValue)] \(kept.text)
            Transcript A:
            \(keptSource.isEmpty ? "(none)" : keptSource)

            B. [\(incoming.action.rawValue)] \(incoming.text)
            Transcript B:
            \(incomingSource.isEmpty ? "(none)" : incomingSource)
            """,
            maxTokens: 8
        )
        let token = answer?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        if token.hasPrefix("A") { return .kept }
        if token.hasPrefix("B") { return .incoming }
        return nil
    }

    static func plain(instructions: String, prompt: String, maxTokens: Int) async -> String? {
        if LLMRouting.usesCloud {
            let text = try? await CloudLLM.complete(
                key: LLMRouting.apiKey,
                instructions: instructions,
                prompt: prompt,
                maxTokens: maxTokens
            )
            let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return trimmed.isEmpty ? nil : trimmed
        }
        guard case .available = SystemLanguageModel.default.availability else { return nil }
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(maximumResponseTokens: maxTokens)
        guard let response = try? await session.respond(to: prompt, options: options) else { return nil }
        let trimmed = response.content.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func match(candidates: [PersonalCandidate], known: [KnownTask]) async -> [PersonalMatchJSON.Item] {
        let existing = known.enumerated().map { index, task in
            "\(index + 1). [\(task.status.rawValue)] \(task.title)"
        }.joined(separator: "\n")
        let fresh = candidates.enumerated().map { index, task in
            "\(index + 1). \(task.title) — \(task.reason)"
        }.joined(separator: "\n")
        let instructions = """
        Decide whether each new candidate is the same commitment as an existing task. \
        Match by the work, even when the wording differs. \
        Set existing to 0 when it is new work. \
        Set cancels only when the candidate says that existing task will not be done. \
        A task that is already finished is not in the list.
        """
        let prompt = """
        Existing tasks:
        \(existing)

        New candidates:
        \(fresh)
        """
        if LLMRouting.usesCloud {
            guard let data = try? await CloudLLM.completeJSON(
                key: LLMRouting.apiKey,
                instructions: instructions,
                prompt: prompt,
                schemaName: "personal_task_matches",
                schema: matchSchema,
                maxTokens: 500
            ), let decoded = try? JSONDecoder().decode(PersonalMatchJSON.self, from: data) else {
                return []
            }
            return decoded.matches
        }
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(maximumResponseTokens: 400)
        guard let response = try? await session.respond(
            to: prompt,
            generating: PersonalMatchBatch.self,
            options: options
        ) else { return [] }
        return response.content.matches.map {
            PersonalMatchJSON.Item(candidate: $0.candidate, existing: $0.existing, cancels: $0.cancels)
        }
    }

    private static func clamp(_ text: String, max: Int) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > max else { return trimmed }
        return String(trimmed.prefix(max)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static let itemSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "items": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "task": ["type": "string"],
                        "reason": ["type": "string"],
                        "quote": ["type": "string"],
                    ],
                    "required": ["task", "reason", "quote"],
                    "additionalProperties": false,
                ],
            ],
        ],
        "required": ["items"],
        "additionalProperties": false,
    ]

    private static let matchSchema: [String: Any] = [
        "type": "object",
        "properties": [
            "matches": [
                "type": "array",
                "items": [
                    "type": "object",
                    "properties": [
                        "candidate": ["type": "integer"],
                        "existing": ["type": "integer"],
                        "cancels": ["type": "boolean"],
                    ],
                    "required": ["candidate", "existing", "cancels"],
                    "additionalProperties": false,
                ],
            ],
        ],
        "required": ["matches"],
        "additionalProperties": false,
    ]
}
