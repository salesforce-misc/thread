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
import NaturalLanguage
import Speech
import QuartzCore
import FoundationModels

/// One live speech engine (Apple or OpenAI). Safe to `feed` from a realtime tap.
protocol LiveTranscriber: AnyObject {
    var onUpdate: ((String, Bool, TimeInterval) -> Void)? { get set }
    var onError: ((Error) -> Void)? { get set }
    /// Set when a second language is running beside the meeting language.
    var peerStatus: String? { get }
    /// Short name of the meeting language while a second language is running.
    var primaryLaneLabel: String? { get }
    func start() async throws
    func feed(_ buffer: AVAudioPCMBuffer)
    func stop() async
}

enum LiveTranscriberFactory {
    static func make(source: TranscriptionSource, peerLocaleIDs: [String] = []) -> any LiveTranscriber {
        if STTRouting.usesOpenAI {
            return OpenAIMeetingTranscriber(source: source)
        }
        let peers = peerLocaleIDs.map { Locale(identifier: $0) }
        return MeetingTranscriber(source: source, locale: MeetingLanguageSetting.locale, peerLocales: peers)
    }
}

/// The Mac keeps only a few speech languages reserved. A recording releases
/// whatever is still held, then reserves the meeting language and each extra.
/// The same set is left in place, so a second meeting does not reload it.
enum SpeechLocaleBudget {
    static func prepare(meeting: Locale, extraIDs: [String]) async -> String {
        let speech = await SpeechTranscriber.supportedLocales
        let dictation = await DictationTranscriber.supportedLocales
        var keep: [Locale] = []
        if let resolved = SpeechLocaleResolver.resolve(meeting, supported: speech) {
            keep.append(resolved)
        }
        for extraID in extraIDs.prefix(NoteLanguages.maxCount) {
            let requested = Locale(identifier: extraID)
            let extra = SpeechLocaleResolver.resolve(requested, supported: speech)
                ?? SpeechLocaleResolver.resolve(requested, supported: dictation)
            if let extra, !keep.contains(where: { $0.identifier(.bcp47) == extra.identifier(.bcp47) }) {
                keep.append(extra)
            }
        }
        let wanted = Set(keep.map { $0.identifier(.bcp47) })
        let held = Set(await AssetInventory.reservedLocales.map { $0.identifier(.bcp47) })
        if !wanted.isEmpty, wanted == held {
            return "locales unchanged \(wanted.sorted().joined(separator: ","))"
        }
        var released: [String] = []
        for locale in await AssetInventory.reservedLocales {
            if await AssetInventory.release(reservedLocale: locale) {
                released.append(locale.identifier(.bcp47))
            }
        }
        var reserved: [String] = []
        for locale in keep {
            if (try? await AssetInventory.reserve(locale: locale)) == true {
                reserved.append(locale.identifier(.bcp47))
            }
        }
        let now = await AssetInventory.reservedLocales.map { $0.identifier(.bcp47) }
        return "locales released=\(released.joined(separator: ",")) reserved=\(reserved.joined(separator: ",")) now=\(now.joined(separator: ","))"
    }
}

/// Wraps one on-device `SpeechAnalyzer` + `SpeechTranscriber` pipeline for a single
/// audio stream. Feed it PCM buffers from any thread; it converts them to the
/// analyzer's preferred format and streams incremental (volatile) + final results.
final class MeetingTranscriber: LiveTranscriber {

    enum TranscriberError: LocalizedError {
        case localeNotSupported(String)
        case noAudioFormat

        var errorDescription: String? {
            switch self {
            case .localeNotSupported(let id): return "Locale \"\(id)\" is not supported for on-device transcription."
            case .noAudioFormat: return "Could not resolve an audio format for the transcriber."
            }
        }
    }

    /// Called with (text, isFinal). `isFinal == false` means a volatile, still-changing guess.
    var onUpdate: ((String, Bool, TimeInterval) -> Void)?
    var onError: ((Error) -> Void)?
    /// Second language's text, for the side-by-side check. Not the saved transcript.
    var onPeer: ((String, Bool) -> Void)?
    /// One in-flight stretch. `title` is Listening or Translating.
    struct LanePhase: Sendable, Equatable {
        var id: String
        var title: String
        var spokenAt: TimeInterval
    }

    /// One line for the language that won this stretch of audio.
    /// Text, isFinal, lane label, spoken start, spoken end.
    var onWinner: ((String, Bool, String, TimeInterval, TimeInterval) -> Void)?
    /// In-flight stretches while extra languages are on. Listening, then Translating.
    var onPhases: (([LanePhase]) -> Void)?
    var onStatus: ((String) -> Void)?
    private(set) var peerStatus: String?
    private(set) var primaryLaneLabel: String?
    /// Seconds on this recorder's clock for the latest result. The mic uses it
    /// to tell a speaker copy from the user's own voice.
    private(set) var audioSpan: (start: TimeInterval, end: TimeInterval)?

    private let source: TranscriptionSource
    private let requestedLocale: Locale
    private let peerLocales: [Locale]
    /// Created in `start()` after the locale is resolved. `stop()` before that does nothing.
    private var analyzer: SpeechAnalyzer?
    private var speechModules: [any SpeechModule] = []
    /// Each extra language has its own analyzer and format. Sharing one with the
    /// meeting model changed when the meeting language finished a sentence.
    private var peerEngines: [PeerEngine] = []

    private var inputBuilder: AsyncStream<AnalyzerInput>.Continuation?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var resultsTasks: [Task<Void, Never>] = []
    private let feedLock = NSLock()
    private var timelineFramePosition: Int64 = 0
    private var peerDraftLogs = 0

    /// When extra languages are running, results go through the picker instead of
    /// every lane being written onto the note.
    private var arbitrating = false
    private var primaryLanguageID = ""
    private var primaryLabel = ""
    private var lanes: [Lane] = []
    private var coveredSpans: [(start: TimeInterval, end: TimeInterval)] = []
    private var laneClosed = false
    private let laneQueue = DispatchQueue(label: "com.thread.lane-pick")
    private var holdItem: DispatchWorkItem?
    private var judgeTasks: [Task<Void, Never>] = []
    /// A phrase the tiny model is still deciding. Later pieces inside its span wait with it.
    private var reservations: [Reservation] = []

    // Apple can deliver many incremental hypotheses within a few milliseconds.
    // Keep only the newest draft from each burst; final results are never delayed.
    private let updateLock = NSLock()
    private var volatileFlushTask: Task<Void, Never>?
    private var volatileGeneration = 0
    private var peerFlushTask: Task<Void, Never>?
    private var peerGeneration = 0

    init(source: TranscriptionSource, locale: Locale = .current, peerLocales: [Locale] = []) {
        self.source = source
        self.requestedLocale = locale
        self.peerLocales = Array(peerLocales.prefix(NoteLanguages.maxCount))
    }

    func start() async throws {
        let (primary, primaryID) = try await resolvePrimary(requestedLocale)
        try await boot(modules: [primary])
        let peers = await resolvePeers(primaryID: primaryID)
        guard !peers.isEmpty else { return }
        prepareArbitration(primaryID: primaryID)
        for peer in peers {
            do {
                try await bootSeparatePeer(peer)
            } catch {
                onStatus?("peer test failed \(peer.id) (\(error.localizedDescription))")
            }
        }
        if peerEngines.isEmpty {
            clearArbitration()
            onStatus?("peer test failed; primary only")
        }
    }

    private struct ResolvedPeer {
        var module: any SpeechModule
        var id: String
        var kind: String
    }

    private func resolvePeers(primaryID: String) async -> [ResolvedPeer] {
        var resolved: [ResolvedPeer] = []
        var seen = Set<String>()
        for requested in peerLocales {
            let peer: ResolvedPeer?
            if let speech = try? await resolveLocale(requested) {
                let id = speech.identifier(.bcp47)
                peer = ResolvedPeer(module: makeModule(speech), id: id, kind: "speech")
            } else if let dictation = await resolveDictationLocale(requested) {
                let id = dictation.identifier(.bcp47)
                peer = ResolvedPeer(module: makeDictationModule(dictation), id: id, kind: "dictation")
            } else {
                peer = nil
                onStatus?("peer test failed \(requested.identifier(.bcp47)) (unsupported)")
            }
            guard let peer, peer.id != primaryID, seen.insert(peer.id).inserted else { continue }
            resolved.append(peer)
            if resolved.count == NoteLanguages.maxCount { break }
        }
        return resolved
    }

    private func makeDictationModule(_ locale: Locale) -> DictationTranscriber {
        DictationTranscriber(
            locale: locale,
            contentHints: [],
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .frequentFinalization],
            attributeOptions: [.audioTimeRange]
        )
    }

    /// A language the meeting models do not have, such as Dutch.
    private func resolveDictationLocale(_ requested: Locale) async -> Locale? {
        let supported = await DictationTranscriber.supportedLocales
        return SpeechLocaleResolver.resolve(requested, supported: supported)
    }

    private func makeModule(_ locale: Locale) -> SpeechTranscriber {
        SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [.volatileResults, .fastResults],
            attributeOptions: [.audioTimeRange]
        )
    }

    private func boot(modules: [any SpeechModule]) async throws {
        try await ensureModelsInstalled(modules)
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: modules) else {
            throw TranscriberError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: modules)
        analyzerFormat = format

        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        inputBuilder = continuation
        speechModules = modules
        self.analyzer = analyzer

        // Subscribe to every module before start, or spoken words have nowhere to land.
        var readyStreams: [AsyncStream<Void>] = []
        for module in modules {
            let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()
            readyStreams.append(readyStream)
            subscribe(module, ready: readyContinuation)
        }
        for ready in readyStreams {
            for await _ in ready { break }
        }
        await Task.yield()
        try await analyzer.start(inputSequence: stream)
        peerStatus = nil
        primaryLaneLabel = nil
        arbitrating = false
    }

    /// Each extra language gets its own analyzer, so the meeting language keeps the recorder it uses alone.
    private func bootSeparatePeer(_ peer: ResolvedPeer) async throws {
        try await ensureModelsInstalled([peer.module])
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [peer.module]) else {
            throw TranscriberError.noAudioFormat
        }
        let analyzer = SpeechAnalyzer(modules: [peer.module])
        let (stream, continuation) = AsyncStream<AnalyzerInput>.makeStream()
        let engine = PeerEngine(
            languageID: peer.id,
            analyzer: analyzer,
            input: continuation,
            format: format
        )
        peerEngines.append(engine)
        addPeerLane(id: peer.id)
        let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()
        subscribePeer(peer.module, engine: engine, ready: readyContinuation)
        for await _ in readyStream { break }
        await Task.yield()
        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            removePeerEngine(engine)
            throw error
        }
        onStatus?("peer test started \(peer.id) \(peer.kind) separate")
    }

    private func prepareArbitration(primaryID: String) {
        let label = SpeechLocaleResolver.shortName(for: primaryID)
        primaryLanguageID = primaryID
        primaryLabel = label
        primaryLaneLabel = label
        arbitrating = onWinner != nil
        laneQueue.sync {
            laneClosed = false
            lanes = [Lane(languageID: primaryID, label: label, isPrimary: true)]
            coveredSpans = []
            holdItem?.cancel()
            holdItem = nil
        }
    }

    private func addPeerLane(id: String) {
        let label = SpeechLocaleResolver.shortName(for: id)
        laneQueue.sync {
            lanes.append(Lane(languageID: id, label: label, isPrimary: false))
        }
        refreshPeerStatus()
    }

    private func refreshPeerStatus() {
        let names = laneQueue.sync { lanes.filter { !$0.isPrimary }.map(\.label) }
        peerStatus = names.isEmpty ? nil : names.joined(separator: ", ")
        if names.isEmpty {
            arbitrating = false
            primaryLaneLabel = nil
        }
    }

    private func clearArbitration() {
        arbitrating = false
        peerStatus = nil
        primaryLaneLabel = nil
        laneQueue.sync {
            lanes = []
            coveredSpans = []
            holdItem?.cancel()
            holdItem = nil
        }
    }

    private func subscribe(_ module: any SpeechModule,
                           ready: AsyncStream<Void>.Continuation) {
        if let speech = module as? SpeechTranscriber {
            let task = Task.detached { [weak self] in
                var iterator = speech.results.makeAsyncIterator()
                ready.yield(())
                ready.finish()
                do {
                    while let result = try await iterator.next() {
                        self?.consume(result)
                    }
                } catch {
                    self?.onError?(error)
                }
            }
            resultsTasks.append(task)
            return
        }
        if let dictation = module as? DictationTranscriber {
            let task = Task.detached { [weak self] in
                var iterator = dictation.results.makeAsyncIterator()
                ready.yield(())
                ready.finish()
                do {
                    while let result = try await iterator.next() {
                        self?.consumeDictation(result)
                    }
                } catch {
                    self?.onError?(error)
                }
            }
            resultsTasks.append(task)
        }
    }

    private func subscribePeer(_ module: any SpeechModule,
                               engine: PeerEngine,
                               ready: AsyncStream<Void>.Continuation) {
        let languageID = engine.languageID
        let label = SpeechLocaleResolver.shortName(for: languageID)
        if let speech = module as? SpeechTranscriber {
            engine.resultsTask = Task.detached { [weak self] in
                var iterator = speech.results.makeAsyncIterator()
                ready.yield(())
                ready.finish()
                do {
                    while let result = try await iterator.next() {
                        self?.consumePeer(result.text, range: result.range, isFinal: result.isFinal,
                                          languageID: languageID, label: label,
                                          finalizedThrough: Self.seconds(result.resultsFinalizationTime))
                    }
                } catch {
                    self?.onError?(error)
                }
            }
            return
        }
        if let dictation = module as? DictationTranscriber {
            engine.resultsTask = Task.detached { [weak self] in
                var iterator = dictation.results.makeAsyncIterator()
                ready.yield(())
                ready.finish()
                do {
                    while let result = try await iterator.next() {
                        self?.consumePeer(result.text, range: result.range, isFinal: result.isFinal,
                                          languageID: languageID, label: label,
                                          finalizedThrough: Self.seconds(result.resultsFinalizationTime))
                    }
                } catch {
                    self?.onError?(error)
                }
            }
        }
    }

    private func consumePeer(_ text: AttributedString,
                             range: CMTimeRange,
                             isFinal: Bool,
                             languageID: String,
                             label: String,
                             finalizedThrough: TimeInterval?) {
        if arbitrating {
            observe(text: text, range: range, isFinal: isFinal,
                    languageID: languageID, label: label, isPrimary: false,
                    finalizedThrough: finalizedThrough)
            return
        }
        let trimmed = String(text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isFinal {
            cancelPeerVolatile()
            onStatus?("peer \(source.rawValue) final \(trimmed)")
            onPeer?(trimmed, true)
        } else {
            queuePeer(trimmed)
        }
    }

    private func queuePeer(_ text: String) {
        updateLock.lock()
        peerGeneration &+= 1
        let generation = peerGeneration
        let shouldLog = peerDraftLogs < 3
        if shouldLog { peerDraftLogs += 1 }
        peerFlushTask?.cancel()
        peerFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return
            }
            self?.deliverPeer(text, generation: generation, log: shouldLog)
        }
        updateLock.unlock()
    }

    private func deliverPeer(_ text: String, generation: Int, log: Bool) {
        updateLock.lock()
        guard generation == peerGeneration else {
            updateLock.unlock()
            return
        }
        peerFlushTask = nil
        updateLock.unlock()
        if log { onStatus?("peer \(source.rawValue) draft \(text)") }
        onPeer?(text, false)
    }

    private func cancelPeerVolatile() {
        updateLock.lock()
        peerGeneration &+= 1
        peerFlushTask?.cancel()
        peerFlushTask = nil
        updateLock.unlock()
    }

    private func consume(_ result: SpeechTranscriber.Result) {
                    let text = String(result.text.characters)
                    rememberSpan(result.range)
                    let receivedUptime = TranscriptionDiagnostics.shared.recordSTTResult(
            source: source,
                        isFinal: result.isFinal,
                        characters: text.count,
                        audioEnd: Self.seconds(CMTimeRangeGetEnd(result.range)),
                        finalizedThrough: Self.seconds(result.resultsFinalizationTime)
                    )
        if arbitrating {
            observe(text: result.text, range: result.range, isFinal: result.isFinal,
                    languageID: primaryLanguageID, label: primaryLabel, isPrimary: true,
                    finalizedThrough: Self.seconds(result.resultsFinalizationTime))
            return
        }
                    if result.isFinal {
            cancelPendingVolatile()
            onUpdate?(text, true, receivedUptime)
                    } else {
            queueVolatile(text, receivedUptime: receivedUptime)
        }
    }

    /// Keyboard-dictation languages, such as Dutch, have no meeting model.
    private func consumeDictation(_ result: DictationTranscriber.Result) {
        let text = String(result.text.characters)
        rememberSpan(result.range)
        let receivedUptime = TranscriptionDiagnostics.shared.recordSTTResult(
            source: source,
            isFinal: result.isFinal,
            characters: text.count,
            audioEnd: Self.seconds(CMTimeRangeGetEnd(result.range)),
            finalizedThrough: Self.seconds(result.resultsFinalizationTime)
        )
        if arbitrating {
            observe(text: result.text, range: result.range, isFinal: result.isFinal,
                    languageID: primaryLanguageID, label: primaryLabel, isPrimary: true,
                    finalizedThrough: Self.seconds(result.resultsFinalizationTime))
            return
        }
        if result.isFinal {
            cancelPendingVolatile()
            onUpdate?(text, true, receivedUptime)
        } else {
            queueVolatile(text, receivedUptime: receivedUptime)
        }
    }

    /// A meeting model when Apple has one. Otherwise the keyboard dictation model.
    private func resolvePrimary(_ requested: Locale) async throws -> (any SpeechModule, String) {
        let speechLocales = await SpeechTranscriber.supportedLocales
        if let speech = SpeechLocaleResolver.resolve(requested, supported: speechLocales) {
            return (makeModule(speech), speech.identifier(.bcp47))
        }
        if let dictation = await resolveDictationLocale(requested) {
            return (makeDictationModule(dictation), dictation.identifier(.bcp47))
        }
        throw TranscriberError.localeNotSupported(requested.identifier(.bcp47))
    }

    /// Thread-safe: safe to call from a realtime audio tap or SCStream callback.
    func feed(_ buffer: AVAudioPCMBuffer) {
        feedLock.lock()
        defer { feedLock.unlock() }
        if let inputBuilder, let analyzerFormat {
            _ = deliver(buffer, format: analyzerFormat, converter: &converter,
                        continuation: inputBuilder, timeline: &timelineFramePosition,
                        recordIngest: true)
        }
        for engine in peerEngines {
            let delivered = deliver(buffer, format: engine.format, converter: &engine.converter,
                                    continuation: engine.input, timeline: &engine.timeline,
                                    recordIngest: false)
            if !delivered, !engine.conversionFailed {
                engine.conversionFailed = true
                onStatus?("peer audio conversion failed \(engine.languageID)")
            }
        }
    }

    func stop() async {
        cancelPendingVolatile()
        cancelPeerVolatile()
        feedLock.lock()
        let builder = inputBuilder
        let engines = peerEngines
        inputBuilder = nil
        for engine in engines { engine.input.finish() }
        feedLock.unlock()
        builder?.finish()
        try? await analyzer?.finalizeAndFinishThroughEndOfInput()
        for engine in engines {
            try? await engine.analyzer.finalizeAndFinishThroughEndOfInput()
        }
        var pending = resultsTasks
        pending.append(contentsOf: engines.compactMap(\.resultsTask))
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for task in pending { await task.value }
            }
            group.addTask { try? await Task.sleep(nanoseconds: 1_000_000_000) }
            await group.next()
            group.cancelAll()
        }
        flushArbiter()
        let judges = laneQueue.sync { () -> [Task<Void, Never>] in
            let tasks = judgeTasks
            judgeTasks = []
            return tasks
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                for task in judges { await task.value }
            }
            group.addTask { try? await Task.sleep(nanoseconds: 4_000_000_000) }
            await group.next()
            group.cancelAll()
        }
        tearDownEngine()
    }

    private func tearDownEngine() {
        resultsTasks.forEach { $0.cancel() }
        resultsTasks = []
        inputBuilder?.finish()
        inputBuilder = nil
        analyzerFormat = nil
        converter = nil
        speechModules = []
        analyzer = nil
        peerDraftLogs = 0
        tearDownPeers()
    }

    private func removePeerEngine(_ engine: PeerEngine) {
        engine.resultsTask?.cancel()
        engine.resultsTask = nil
        engine.input.finish()
        peerEngines.removeAll { $0 === engine }
        laneQueue.sync {
            lanes.removeAll { !$0.isPrimary && $0.languageID == engine.languageID }
        }
        refreshPeerStatus()
    }

    private func tearDownPeers() {
        for engine in peerEngines {
            engine.resultsTask?.cancel()
            engine.input.finish()
        }
        peerEngines = []
        peerStatus = nil
        primaryLaneLabel = nil
        arbitrating = false
        laneQueue.sync {
            laneClosed = true
            holdItem?.cancel()
            holdItem = nil
            lanes = []
            coveredSpans = []
            reservations = []
        }
        cancelPeerVolatile()
    }

    // MARK: - Winner

    private final class PeerEngine {
        let languageID: String
        let analyzer: SpeechAnalyzer
        var resultsTask: Task<Void, Never>?
        let input: AsyncStream<AnalyzerInput>.Continuation
        let format: AVAudioFormat
        var converter: AVAudioConverter?
        var timeline: Int64 = 0
        var conversionFailed = false

        init(languageID: String,
             analyzer: SpeechAnalyzer,
             input: AsyncStream<AnalyzerInput>.Continuation,
             format: AVAudioFormat) {
            self.languageID = languageID
            self.analyzer = analyzer
            self.input = input
            self.format = format
        }
    }

    private struct Utterance {
        var text: String
        var start: TimeInterval
        var end: TimeInterval
        var label: String
        var languageID: String
        var isPrimary: Bool
        var heldSince: Date
    }

    private struct Lane {
        var languageID: String
        var label: String
        var isPrimary: Bool
        var finals: [Utterance] = []
        var draft: Utterance?
        /// Audio time this recorder has finished and will not revise.
        var finalizedThrough: TimeInterval = 0
    }

    private struct Opponent {
        var label: String
        var text: String
        var start: TimeInterval
        var end: TimeInterval
        var confidence: Double
    }

    private struct Pick {
        var label: String
        var text: String
        var start: TimeInterval
        var end: TimeInterval
        /// How far the kept line actually runs. Past `end` when another recorder
        /// heard the same language continue and that ending was kept.
        var coveredEnd: TimeInterval
        /// When the winning words were spoken. Coverage may start earlier.
        var spokenStart: TimeInterval
        var confidence: Double
        var opponents: [Opponent]
    }

    private let phraseDeadline: TimeInterval = 7

    private func observe(text: AttributedString,
                         range: CMTimeRange,
                         isFinal: Bool,
                         languageID: String,
                         label: String,
                         isPrimary: Bool,
                         finalizedThrough: TimeInterval?) {
        let plain = String(text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !languageID.isEmpty, !label.isEmpty, !plain.isEmpty else { return }
        let start = Self.seconds(range.start) ?? 0
        let end = max(Self.seconds(CMTimeRangeGetEnd(range)) ?? start, start + 0.001)
        let utterance = Utterance(
            text: plain, start: start, end: end,
            label: label, languageID: languageID, isPrimary: isPrimary,
            heldSince: Date()
        )
        laneQueue.async { [weak self] in
            guard let self, !self.laneClosed else { return }
            guard let index = self.lanes.firstIndex(where: {
                $0.languageID == languageID && $0.isPrimary == isPrimary
            }) else { return }
            var through = self.lanes[index].finalizedThrough
            if let finalizedThrough { through = max(through, finalizedThrough) }
            if isFinal { through = max(through, utterance.end) }
            self.lanes[index].finalizedThrough = through
            if isFinal {
                Self.store(utterance, into: &self.lanes[index].finals)
                self.lanes[index].draft = nil
            } else {
                self.lanes[index].draft = utterance
            }
            self.resolve(finalizing: false)
            self.showLive()
            self.armHold()
        }
    }

    /// Checks again when the oldest held phrase hits its deadline.
    private func armHold() {
        holdItem?.cancel()
        var due: Date?
        for lane in lanes.indices {
            for held in lanes[lane].finals {
                let limit = peerStillOpen(held, lane: lane) ? phraseDeadline + 8 : phraseDeadline
                let deadline = held.heldSince.addingTimeInterval(limit)
                due = min(due ?? deadline, deadline)
            }
        }
        for reservation in reservations where reservation.runningGeneration != reservation.generation {
            let deadline = reservation.touched.addingTimeInterval(0.8)
            due = min(due ?? deadline, deadline)
        }
        guard let due else {
            holdItem = nil
            return
        }
        let delay = max(0.05, due.timeIntervalSinceNow)
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.holdItem = nil
            guard !self.laneClosed else { return }
            self.resolve(finalizing: false)
            self.showLive()
            self.armHold()
        }
        holdItem = item
        laneQueue.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func flushArbiter() {
        laneQueue.sync {
            holdItem?.cancel()
            holdItem = nil
            resolve(finalizing: true)
            showLive()
        }
    }

    private struct Reservation {
        let id = UUID()
        var start: TimeInterval
        var end: TimeInterval
        var group: [Utterance]
        var generation = 1
        var runningGeneration = 0
        /// Last time a line joined this phrase. The saved line waits briefly so a later clause can arrive.
        var touched = Date()
    }

    private func resolve(finalizing: Bool) {
        absorbReserved()
        var progressed = true
        while progressed {
            progressed = false
            for lane in lanes.indices {
                var index = 0
                while index < lanes[lane].finals.count {
                    let seed = lanes[lane].finals[index]
                    if alreadyCovered(seed) || absorb(seed) {
                        lanes[lane].finals.remove(at: index)
                        progressed = true
                        continue
                    }
                    guard finalizing || phraseReady(seed, lane: lane) else {
                        index += 1
                        continue
                    }
                    var group = [seed]
                    var matches: [(lane: Int, index: Int)] = []
                    for other in lanes.indices where other != lane {
                        if let match = lanes[other].finals.firstIndex(where: { Self.overlaps(seed, $0) }) {
                            group.append(lanes[other].finals[match])
                            matches.append((other, match))
                        }
                    }
                    for match in matches.sorted(by: { lhs, rhs in
                        if lhs.lane != rhs.lane { return lhs.lane > rhs.lane }
                        return lhs.index > rhs.index
                    }) {
                        lanes[match.lane].finals.remove(at: match.index)
                    }
                    if let seedIndex = lanes[lane].finals.firstIndex(where: {
                        $0.languageID == seed.languageID && $0.start == seed.start && $0.text == seed.text
                    }) {
                        lanes[lane].finals.remove(at: seedIndex)
                    }
                    settle(group)
                    progressed = true
                }
            }
        }
        absorbReserved()
        flushReservations(finalizing: finalizing)
        reportPhases()
    }

    /// One status line per stretch still being decided. A stretch someone is still
    /// saying is Listening. One whose other languages are finishing is Translating.
    private func reportPhases() {
        guard arbitrating else {
            onPhases?([])
            return
        }
        var phases: [LanePhase] = []
        for reservation in reservations {
            let start = reservation.group.map(\.start).min() ?? reservation.start
            phases.append(LanePhase(id: reservation.id.uuidString, title: "Translating", spokenAt: start))
        }
        let pending = lanes.flatMap(\.finals).filter { utterance in
            !reservations.contains { Self.fallsInside(utterance, start: $0.start, end: $0.end) }
        }.sorted { $0.start < $1.start }
        var clusters: [(id: String, start: TimeInterval, end: TimeInterval)] = []
        for utterance in pending {
            if let index = clusters.firstIndex(where: {
                utterance.start <= $0.end + 1.0 && utterance.end >= $0.start - 0.2
            }) {
                clusters[index].start = min(clusters[index].start, utterance.start)
                clusters[index].end = max(clusters[index].end, utterance.end)
            } else {
                clusters.append(("wait-\(Int(utterance.start * 10))", utterance.start, utterance.end))
            }
        }
        for cluster in clusters {
            phases.append(LanePhase(id: cluster.id, title: "Translating", spokenAt: cluster.start))
        }
        if let draft = lanes.compactMap(\.draft).min(by: { $0.start < $1.start }) {
            let covered = reservations.contains { Self.fallsInside(draft, start: $0.start, end: $0.end) }
                || clusters.contains { draft.start <= $0.end + 0.3 && draft.end >= $0.start - 0.2 }
            if !covered {
                phases.append(LanePhase(id: "listen-\(Int(draft.start * 10))", title: "Listening", spokenAt: draft.start))
            }
        }
        onPhases?(phases)
    }

    /// Pulls queued lines into a phrase the model is already deciding.
    private func absorbReserved() {
        for lane in lanes.indices {
            lanes[lane].finals.removeAll { absorb($0) }
        }
    }

    /// Keeps a line with the open phrase when most of it falls inside that phrase's audio.
    /// A sentence that only clips the end of the span stays the next phrase.
    private func absorb(_ utterance: Utterance) -> Bool {
        guard let index = reservations.firstIndex(where: { Self.fallsInside(utterance, start: $0.start, end: $0.end) }) else {
            return false
        }
        return add(utterance, to: index)
    }

    private func absorb(group: [Utterance]) -> Bool {
        guard let index = reservations.firstIndex(where: { reservation in
            group.contains { Self.fallsInside($0, start: reservation.start, end: reservation.end) }
        }) else { return false }
        var added = false
        for utterance in group where add(utterance, to: index) {
            added = true
        }
        if added {
            let names = reservations[index].group.map(\.label).joined(separator: "+")
            onStatus?("phrase held \(names)")
        }
        return true
    }

    private func add(_ utterance: Utterance, to index: Int) -> Bool {
        let duplicate = reservations[index].group.contains {
            $0.languageID == utterance.languageID && $0.start == utterance.start && $0.text == utterance.text
        }
        guard !duplicate else { return false }
        reservations[index].group.append(utterance)
        reservations[index].generation += 1
        reservations[index].touched = Date()
        return true
    }

    private static func fallsInside(_ utterance: Utterance, start: TimeInterval, end: TimeInterval) -> Bool {
        let duration = max(utterance.end - utterance.start, 0.001)
        let overlap = max(0, min(utterance.end, end) - max(utterance.start, start))
        return overlap / duration > 0.6
    }

    /// Every other recorder has reported on this stretch. A late other language keeps the line open
    /// longer, so a phrase spoken in that language can still join.
    private func phraseReady(_ utterance: Utterance, lane: Int) -> Bool {
        let waiting = peerStillOpen(utterance, lane: lane)
        let limit = waiting ? phraseDeadline + 8 : phraseDeadline
        if Date().timeIntervalSince(utterance.heldSince) >= limit { return true }
        return !waiting
    }

    /// Another recorder is still on this stretch: a draft overlaps it, or it has neither a final nor a pass.
    private func peerStillOpen(_ utterance: Utterance, lane: Int) -> Bool {
        for other in lanes.indices where other != lane {
            if let draft = lanes[other].draft, Self.overlaps(utterance, draft) { return true }
            let hasFinal = lanes[other].finals.contains { Self.overlaps(utterance, $0) }
            let passed = lanes[other].finalizedThrough + 0.15 >= utterance.end
            if !hasFinal && !passed { return true }
        }
        return false
    }

    private func showLive() {
        var options = lanes.compactMap(\.draft)
        if options.isEmpty {
            options = lanes.flatMap(\.finals)
        }
        guard let winner = Self.leading(options) else {
            onWinner?("", false, "", 0, 0)
            return
        }
        onWinner?(winner.text, false, winner.label, winner.start, winner.end)
    }

    /// Experimental. One sentence from the recognizer that matches it. The other is dropped.
    private var catinat: Bool {
        UserDefaults.standard.bool(forKey: AppSettings.catinatKey)
    }

    /// Saves each spoken sentence from the recognizer whose language it matches.
    /// Overlapping text from the other recognizer is not written.
    private func commitCatinat(_ group: [Utterance]) {
        let sentences = group
            .flatMap { Self.sentenceUtterances($0) }
            .sorted { $0.start < $1.start }
        var kept: [Utterance] = []
        for sentence in sentences {
            if kept.contains(where: { Self.overlaps($0, sentence) }) { continue }
            let cluster = sentences.filter { Self.overlaps($0, sentence) }
            guard let winner = Self.leading(cluster) else { continue }
            kept.append(winner)
            onStatus?("catinat \(winner.label) \"\(Self.clip(winner.text))\"")
            commit(Pick(
                label: winner.label,
                text: winner.text,
                start: winner.start,
                end: winner.end,
                coveredEnd: winner.end,
                spokenStart: winner.start,
                confidence: Self.languageScore(text: winner.text, languageID: winner.languageID).confidence,
                opponents: []
            ))
        }
    }

    /// Joins the base-language pieces. A foreign line replaces them only when that whole line
    /// is its language. A phrase inside a mixed line is kept. Two recorders must agree only
    /// when the extra words are still the base language.
    private func settle(_ group: [Utterance]) {
        if absorb(group: group) { return }
        if Self.shouldDrop(group, baseID: primaryLanguageID) {
            let span = Self.span(of: group)
            if span.end > span.start {
                coveredSpans.append((span.start, span.end))
            }
            let names = group.map { "\($0.label) \"\(Self.clip($0.text))\"" }.joined(separator: ", ")
            onStatus?("drop \(names)")
            return
        }
        if catinat {
            commitCatinat(group)
            return
        }
        let choice = Self.choice(group, baseID: primaryLanguageID)
        let span = Self.span(of: group)
        guard choice.hold else {
            let names = group.map(\.label).joined(separator: "+")
            onStatus?("phrase \(names)")
            if !choice.note.isEmpty { onStatus?(choice.note) }
            commitJoined(choice, span: span)
            return
        }
        reservations.append(Reservation(start: span.start, end: span.end, group: group))
        absorbReserved()
    }

    /// Saves a held phrase once the base language has had a moment to finish its clauses.
    private func flushReservations(finalizing: Bool) {
        var index = 0
        while index < reservations.count {
            let reservation = reservations[index]
            if reservation.runningGeneration == reservation.generation {
                index += 1
                continue
            }
            let ordered = reservation.group.enumerated().sorted { lhs, rhs in
                if lhs.element.isPrimary != rhs.element.isPrimary { return lhs.element.isPrimary }
                return lhs.offset < rhs.offset
            }.map(\.element)
            if catinat {
                reservations.remove(at: index)
                commitCatinat(ordered)
                continue
            }
            let choice = Self.choice(ordered, baseID: primaryLanguageID)
            if choice.hold && !finalizing && !phraseSettled(reservations[index]) {
                index += 1
                continue
            }
            let generation = reservation.generation
            let id = reservation.id
            reservations[index].runningGeneration = generation
            let names = ordered.map(\.label).joined(separator: "+")
            onStatus?("phrase \(names)")
            if !choice.note.isEmpty { onStatus?(choice.note) }
            guard choice.rewrite else {
                let spanNow = (start: reservations[index].start, end: reservations[index].end)
                reservations.remove(at: index)
                commitJoined(choice, span: spanNow)
                continue
            }
            let base = primaryLabel.isEmpty ? "the meeting language" : primaryLabel
            let anchorText = choice.pick.text
            let others = choice.continuations
            let phrases = choice.phrases
            if !phrases.isEmpty {
                let listed = phrases.map { "\($0.label) \"\(Self.clip($0.text))\"" }.joined(separator: ", ")
                onStatus?("switch \(listed)")
            }
            index += 1
            let task = Task { [weak self] in
                let rewritten = await LaneJudge.rewrite(
                    base: base, anchor: anchorText, others: others, phrases: phrases
                )
                self?.laneQueue.sync {
                    guard let self, !self.laneClosed else { return }
                    guard let current = self.reservations.firstIndex(where: { $0.id == id }),
                          self.reservations[current].generation == generation else { return }
                    let spanNow = (start: self.reservations[current].start, end: self.reservations[current].end)
                    self.reservations.remove(at: current)
                    var pick = choice.pick
                    pick = Self.widen(pick, to: spanNow)
                    let line = rewritten?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    let onScript = phrases.isEmpty || Self.staysOnScript(line, anchor: anchorText, phrases: phrases)
                    if Self.keepsAnchor(line, anchor: anchorText), onScript {
                        pick.text = Self.withPhrases(line, phrases: phrases)
                        self.onStatus?("rewrite \"\(Self.clip(pick.text))\"")
                    } else if !phrases.isEmpty {
                        pick.text = Self.withPhrases(anchorText, phrases: phrases)
                        self.onStatus?("switch fallback")
                    } else {
                        self.onStatus?("rewrite fallback")
                    }
                    self.commit(pick)
                }
            }
            judgeTasks.append(task)
        }
    }

    /// The base recorder has finished this stretch, or nothing new has joined for a moment.
    private func phraseSettled(_ reservation: Reservation) -> Bool {
        if Date().timeIntervalSince(reservation.touched) >= 0.8 { return true }
        guard let primary = lanes.first(where: \.isPrimary) else { return true }
        return primary.draft == nil && primary.finalizedThrough + 0.15 >= reservation.end
    }

    private func commitJoined(_ choice: Choice, span: (start: TimeInterval, end: TimeInterval)) {
        var pick = Self.widen(choice.pick, to: span)
        if choice.joined {
            onStatus?("join \(choice.pick.label) \"\(Self.clip(choice.pick.text))\"")
        }
        if !choice.phrases.isEmpty {
            pick.text = Self.withPhrases(pick.text, phrases: choice.phrases)
            let listed = choice.phrases.map { "\($0.label) \"\(Self.clip($0.text))\"" }.joined(separator: ", ")
            onStatus?("switch \(listed)")
        }
        commit(pick)
    }

    private static func span(of group: [Utterance]) -> (start: TimeInterval, end: TimeInterval) {
        let start = group.map(\.start).min() ?? 0
        let end = group.map(\.end).max() ?? start
        return (start, end)
    }

    private static func widen(_ pick: Pick, to span: (start: TimeInterval, end: TimeInterval)) -> Pick {
        var copy = pick
        copy.start = min(copy.start, span.start)
        copy.coveredEnd = max(copy.coveredEnd, span.end)
        return copy
    }

    private struct Choice {
        var pick: Pick
        var joined: Bool
        var hold: Bool
        var rewrite: Bool
        var continuations: [(label: String, text: String)]
        /// Words a single other recorder heard in its own language.
        var phrases: [(label: String, text: String)]
        /// English clauses removed before the line was saved.
        var note: String
    }

    /// The base-language sentences, in spoken order, are one line. A foreign line
    /// replaces that line only when no base sentence remains. A foreign sentence
    /// is added once, unless it only repeats a base sentence.
    private static func choice(_ group: [Utterance], baseID: String) -> Choice {
        let primaryPieces = group.filter(\.isPrimary)
        let foreign = group.filter { !$0.isPrimary }
        let split = keptBase(primaryPieces, baseID: baseID)
        let primary = split.kept
        let note = split.dropped.map { "drop \($0.label) \"\(clip($0.text))\"" }.joined(separator: "; ")
        let matchedForeign = foreign.filter {
            languageScore(text: $0.text, languageID: $0.languageID).matches
        }
        let base = joinedBase(primary)
        let resolvedBase = base?.languageID ?? baseID
        let phrasesAll = acceptedPhrases(foreignPhrases(in: group, baseID: baseID), base: base?.text ?? "")
        // A foreign line replaces the stretch only when no base sentence remains.
        let replacing = base == nil ? matchedForeign : []
        var candidates: [Utterance] = []
        if let base { candidates.append(base) }
        candidates.append(contentsOf: replacing)
        guard var winner = leading(candidates) ?? base ?? leading(replacing) else {
            return Choice(
                pick: Pick(label: "", text: "", start: 0, end: 0, coveredEnd: 0, spokenStart: 0,
                           confidence: 0, opponents: []),
                joined: false, hold: false, rewrite: false, continuations: [], phrases: [], note: note
            )
        }
        var phrases = winner.isPrimary ? phrasesAll : []
        if winner.isPrimary, !phrases.isEmpty {
            winner.text = withoutMishear(winner.text, lines: foreign, phrases: phrases)
        }
        if !winner.isPrimary,
           !languageScore(text: winner.text, languageID: winner.languageID).matches {
            let only = foreignPhrases(in: [winner], baseID: resolvedBase)
            if !only.isEmpty {
                winner.text = only.map(\.text).joined(separator: " ")
                phrases = only
            }
        }
        let opponents = group.filter { item in
            if winner.isPrimary && item.isPrimary { return false }
            return !(item.languageID == winner.languageID && item.start == winner.start && item.text == winner.text)
        }.map { item in
            Opponent(
                label: item.label, text: item.text, start: item.start, end: item.end,
                confidence: languageScore(text: item.text, languageID: item.languageID).confidence
            )
        }
        let anchorWords = matchTokens(winner.text).count
        let score = languageScore(text: winner.text, languageID: winner.languageID).confidence
        let continuing = winner.isPrimary ? foreign.filter { other in
            guard !languageScore(text: other.text, languageID: other.languageID).matches else { return false }
            return matchTokens(other.text).count >= anchorWords + 3
        } : []
        let spanEnd = group.map(\.end).max() ?? winner.end
        let switching = !phrases.isEmpty
        let extending = continuing.count >= 2
        let hold = winner.isPrimary && (spanEnd > winner.end + 0.4 || switching)
        let modelReady = {
            if case .available = SystemLanguageModel.default.availability { return true }
            return false
        }()
        let context: [(label: String, text: String)]
        if switching {
            context = []
        } else {
            context = continuing.map { ($0.label, $0.text) }
        }
        return Choice(
            pick: Pick(
                label: winner.label, text: winner.text, start: winner.start, end: winner.end,
                coveredEnd: winner.end, spokenStart: winner.start,
                confidence: score, opponents: opponents
            ),
            joined: winner.isPrimary && primary.count > 1,
            hold: hold,
            rewrite: modelReady && winner.isPrimary && (switching || extending),
            continuations: context,
            phrases: phrases,
            note: note
        )
    }

    /// Keeps each base sentence that scores as the base language. A sentence that does not is dropped.
    /// A fragment too short to score stays.
    private static func keptBase(_ pieces: [Utterance], baseID: String) -> (kept: [Utterance], dropped: [Utterance]) {
        var kept: [Utterance] = []
        var dropped: [Utterance] = []
        for piece in pieces {
            for sentence in sentenceUtterances(piece) {
                let text = sentence.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let matches = text.count < 8 || languageScore(text: sentence.text, languageID: baseID).matches
                if matches {
                    kept.append(sentence)
                } else {
                    dropped.append(sentence)
                }
            }
        }
        return (kept, dropped)
    }

    /// One base recorder final, split into sentences, each with its share of that final's audio time.
    private static func sentenceUtterances(_ piece: Utterance) -> [Utterance] {
        let chunks = sentenceChunks(piece.text)
        guard chunks.count > 1, piece.end > piece.start else { return [piece] }
        let total = max(piece.text.count, 1)
        let duration = piece.end - piece.start
        var searchFrom = piece.text.startIndex
        var sentences: [Utterance] = []
        for chunk in chunks {
            var copy = piece
            copy.text = chunk
            if let range = piece.text.range(of: chunk, range: searchFrom..<piece.text.endIndex) {
                let startIndex = piece.text.distance(from: piece.text.startIndex, to: range.lowerBound)
                let endIndex = piece.text.distance(from: piece.text.startIndex, to: range.upperBound)
                copy.start = piece.start + duration * (Double(startIndex) / Double(total))
                copy.end = max(piece.start + duration * (Double(endIndex) / Double(total)), copy.start + 0.001)
                searchFrom = range.upperBound
            }
            sentences.append(copy)
        }
        return sentences
    }

    /// A foreign bubble with no real words in that language is noise.
    private static func shouldDrop(_ group: [Utterance], baseID: String) -> Bool {
        guard !group.contains(where: \.isPrimary) else { return false }
        if group.contains(where: { languageScore(text: $0.text, languageID: $0.languageID).matches }) {
            return false
        }
        return foreignPhrases(in: group, baseID: baseID).isEmpty
    }

    /// Sentences inside another recorder's line that are actually in that language.
    /// A line that also contains the base language still contributes its foreign sentences.
    private static func foreignPhrases(in group: [Utterance], baseID: String) -> [(label: String, text: String)] {
        var phrases: [(label: String, text: String)] = []
        for line in group where !line.isPrimary {
            let spans = ownLanguageSpans(text: line.text, languageID: line.languageID, baseID: baseID)
            for span in uniqueSpans(spans) where matchTokens(span).count >= 4 {
                phrases.append((line.label, span))
            }
        }
        return phrases
    }

    /// A sentence, not a short scrap, whose language is this recorder's and not the base language.
    /// An English opening on that sentence is cut off when the tail is the foreign sentence.
    private static func ownLanguageSpans(text: String, languageID: String, baseID: String) -> [String] {
        sentenceChunks(text).compactMap { chunk in
            foreignSentence(chunk, languageID: languageID, baseID: baseID)
        }
    }

    private static func foreignSentence(_ chunk: String, languageID: String, baseID: String) -> String? {
        let words = chunk.split { $0.isWhitespace }.map(String.init)
        guard words.count >= 4 else { return nil }
        var best: (tail: String, confidence: Double)?
        if words.count >= 5, !baseID.isEmpty {
            for cut in 1...(words.count - 4) {
                let head = words[..<cut].joined(separator: " ")
                let tail = words[cut...].joined(separator: " ")
                guard matchTokens(tail).count >= 4 else { continue }
                guard languageScore(text: tail, languageID: languageID).matches else { continue }
                if languageScore(text: tail, languageID: baseID).matches { continue }
                let headScore = languageScore(text: head, languageID: baseID)
                let confidence = head.count >= 8 && headScore.matches ? headScore.confidence : 0
                guard head.count < 8 || headScore.matches else { continue }
                if best == nil || confidence >= (best?.confidence ?? 0) {
                    best = (tail, confidence)
                }
            }
        }
        if let best, best.confidence > 0 { return best.tail }
        guard languageScore(text: chunk, languageID: languageID).matches else { return nil }
        if !baseID.isEmpty, languageScore(text: chunk, languageID: baseID).matches { return nil }
        return chunk
    }

    /// Drops a foreign sentence that is only a garbled repeat of the base sentence already kept.
    private static func acceptedPhrases(_ phrases: [(label: String, text: String)],
                                        base: String) -> [(label: String, text: String)] {
        guard !base.isEmpty else { return phrases }
        var kept: [(label: String, text: String)] = []
        for phrase in phrases {
            let trimmed = trimmingRepeatedOpening(phrase.text, base: base)
            guard matchTokens(trimmed).count >= 4 else { continue }
            if repeatsBase(trimmed, base: base) { continue }
            kept.append((phrase.label, trimmed))
        }
        return kept
    }

    /// Cuts a foreign sentence where its opening only repeats the base sentence.
    private static func trimmingRepeatedOpening(_ phrase: String, base: String) -> String {
        let words = phrase.split { $0.isWhitespace }.map(String.init)
        let baseTokens = matchTokens(base)
        guard words.count >= 4, !baseTokens.isEmpty else { return phrase }
        var matched = 0
        var index = 0
        var cut = 0
        while index < words.count {
            if wordEchoes(words[index], baseTokens: baseTokens) {
                matched += 1
                cut = index + 1
                index += 1
                continue
            }
            let lookahead = min(index + 3, words.count)
            if let next = ((index + 1)..<lookahead).first(where: { wordEchoes(words[$0], baseTokens: baseTokens) }) {
                index = next
                continue
            }
            break
        }
        guard matched >= 2, cut < words.count else { return phrase }
        var rest = Array(words[cut...])
        var nibbled = 0
        while nibbled < 2, rest.count >= 5, isResidue(rest[0]) {
            rest.removeFirst()
            nibbled += 1
        }
        let text = rest.joined(separator: " ")
        guard matchTokens(text).count >= 4 else { return phrase }
        return text
    }

    private static func repeatsBase(_ phrase: String, base: String) -> Bool {
        let phraseTokens = matchTokens(phrase).filter { $0.count >= 3 }
        guard phraseTokens.count >= 2 else { return false }
        let baseTokens = matchTokens(base)
        guard !baseTokens.isEmpty else { return false }
        let found = phraseTokens.filter { token in
            baseTokens.contains { similarWord($0, token) || similarWord(token, $0) }
        }.count
        return found * 2 >= phraseTokens.count
    }

    private static func wordEchoes(_ word: String, baseTokens: [String]) -> Bool {
        matchTokens(word).contains { token in
            guard token.count >= 3 else { return false }
            return baseTokens.contains { similarWord($0, token) || similarWord(token, $0) }
        }
    }

    /// A short plain word left between the English opening and the foreign sentence.
    private static func isResidue(_ word: String) -> Bool {
        let token = matchTokens(word).joined()
        guard !token.isEmpty, token.count <= 6 else { return false }
        return token.unicodeScalars.allSatisfy(\.isASCII)
    }

    private static func sentenceChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var current = ""
        let characters = Array(text)
        for index in characters.indices {
            let character = characters[index]
            current.append(character)
            guard ".!?".contains(character) else { continue }
            let next = index + 1 < characters.count ? characters[index + 1] : " "
            guard next == " " || next == "\n" || index + 1 == characters.count else { continue }
            let trimmed = current.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { chunks.append(trimmed) }
            current = ""
        }
        let tail = current.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tail.isEmpty { chunks.append(tail) }
        return chunks
    }

    private static func uniqueSpans(_ spans: [String]) -> [String] {
        var kept: [String] = []
        for span in spans {
            let tokens = matchTokens(span)
            let covered = kept.contains { existing in
                let have = matchTokens(existing)
                let found = tokens.filter { have.contains($0) }.count
                return !tokens.isEmpty && found * 2 >= tokens.count
            }
            if !covered { kept.append(span) }
        }
        return kept
    }

    /// Drops the base-language words that are only a guess at a foreign sentence.
    /// The opening both recorders heard stays. The foreign sentence replaces the guess.
    private static func withoutMishear(_ english: String,
                                       lines: [Utterance],
                                       phrases: [(label: String, text: String)]) -> String {
        let words = english.split { $0.isWhitespace }.map(String.init)
        guard words.count > 3 else { return english }
        var bestKeep: Int?
        for phrase in phrases {
            guard let line = lines.first(where: { $0.label == phrase.label && $0.text.contains(phrase.text) }),
                  let range = line.text.range(of: phrase.text) else { continue }
            let opening = String(line.text[..<range.lowerBound])
            guard let keep = sharedPrefixCount(english: words, opening: opening),
                  keep < words.count else { continue }
            bestKeep = max(bestKeep ?? 0, keep)
        }
        guard let bestKeep, bestKeep >= 3 else { return english }
        return words.prefix(bestKeep).joined(separator: " ")
    }

    /// How many English words match the other recorder's opening, through the end of that sentence.
    private static func sharedPrefixCount(english: [String], opening: String) -> Int? {
        let prefix = opening.split { $0.isWhitespace }.map(String.init)
        guard !prefix.isEmpty else { return nil }
        var index = 0
        var cursor = 0
        var matched = 0
        var skips = 0
        while index < english.count, cursor < prefix.count {
            if similarWord(english[index], prefix[cursor]) {
                index += 1
                cursor += 1
                matched += 1
                skips = 0
                continue
            }
            if index + 1 < english.count, similarWord(english[index + 1], prefix[cursor]) {
                index += 1
                skips += 1
            } else if cursor + 1 < prefix.count, similarWord(english[index], prefix[cursor + 1]) {
                cursor += 1
                skips += 1
            } else {
                break
            }
            if skips > 2 { break }
        }
        guard matched >= 3 else { return nil }
        var end = index
        if end > 0, end < english.count, !hasSentenceEnd(english[end - 1]) {
            var extra = 0
            while end < english.count, extra < 4 {
                end += 1
                extra += 1
                if hasSentenceEnd(english[end - 1]) { break }
            }
            if !hasSentenceEnd(english[end - 1]) { end = index }
        }
        return end
    }

    private static func similarWord(_ left: String, _ right: String) -> Bool {
        let a = matchTokens(left).joined()
        let b = matchTokens(right).joined()
        guard !a.isEmpty, !b.isEmpty else { return false }
        if a == b { return true }
        guard a.count >= 3, b.count >= 3 else { return false }
        return a.hasPrefix(b) || b.hasPrefix(a)
    }

    private static func hasSentenceEnd(_ word: String) -> Bool {
        word.contains { ".!?".contains($0) }
    }

    /// Adds a foreign phrase the rewrite left out.
    private static func withPhrases(_ line: String, phrases: [(label: String, text: String)]) -> String {
        var result = line.trimmingCharacters(in: .whitespacesAndNewlines)
        for phrase in phrases {
            let tokens = matchTokens(phrase.text)
            guard !tokens.isEmpty else { continue }
            let have = matchTokens(result)
            let found = tokens.filter { have.contains($0) }.count
            if found * 2 >= tokens.count { continue }
            if !result.isEmpty { result += " " }
            result += phrase.text
        }
        return result
    }

    /// Base-language clauses of one stretch, oldest spoken word first.
    private static func joinedBase(_ pieces: [Utterance]) -> Utterance? {
        let ordered = pieces.sorted { lhs, rhs in
            if lhs.start != rhs.start { return lhs.start < rhs.start }
            return lhs.end < rhs.end
        }
        guard var joined = ordered.first else { return nil }
        joined.text = ordered
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        joined.start = ordered.map(\.start).min() ?? joined.start
        joined.end = ordered.map(\.end).max() ?? joined.end
        return joined
    }

    /// The reply may only use the English line and the foreign sentences already found.
    private static func staysOnScript(_ line: String,
                                      anchor: String,
                                      phrases: [(label: String, text: String)]) -> Bool {
        let allowed = Set(matchTokens(anchor) + phrases.flatMap { matchTokens($0.text) })
        let used = matchTokens(line)
        guard !used.isEmpty else { return false }
        return used.allSatisfy { allowed.contains($0) }
    }

    /// A rewrite has to keep the base line. A shorter reply is the model dropping clauses.
    private static func keepsAnchor(_ line: String, anchor: String) -> Bool {
        let rewritten = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rewritten.isEmpty else { return false }
        return matchTokens(rewritten).count + 1 >= matchTokens(anchor).count
    }

    private static func clip(_ text: String) -> String {
        text.count > 80 ? String(text.prefix(80)) : text
    }

    private func commit(_ pick: Pick) {
        guard !pick.text.isEmpty else { return }
        let end = max(pick.end, pick.coveredEnd)
        if end > pick.start {
            coveredSpans.append((pick.start, end))
        }
        onWinner?(pick.text, true, pick.label, pick.start, end)
        onStatus?(Self.pickLog(pick))
    }

    private func alreadyCovered(_ utterance: Utterance) -> Bool {
        let duration = max(utterance.end - utterance.start, 0.001)
        let overlap = coveredSpans.reduce(0.0) { partial, span in
            let start = max(utterance.start, span.start)
            let end = min(utterance.end, span.end)
            return partial + max(0, end - start)
        }
        return overlap / duration > 0.6
    }

    private static func store(_ utterance: Utterance, into finals: inout [Utterance]) {
        if let last = finals.last, overlaps(last, utterance) {
            var kept = utterance
            kept.heldSince = min(last.heldSince, utterance.heldSince)
            finals[finals.count - 1] = kept
        } else {
            finals.append(utterance)
        }
    }

    private static func overlaps(_ left: Utterance, _ right: Utterance) -> Bool {
        left.start < right.end - 0.05 && right.start < left.end - 0.05
    }

    private static func matchTokens(_ text: String) -> [String] {
        text.split { !$0.isLetter && !$0.isNumber }.map { String($0).lowercased() }
    }

    private static func leading(_ options: [Utterance]) -> Utterance? {
        guard var best = options.first else { return nil }
        var bestScore = languageScore(text: best.text, languageID: best.languageID)
        for option in options.dropFirst() {
            let score = languageScore(text: option.text, languageID: option.languageID)
            let take: Bool
            if score.matches != bestScore.matches {
                take = score.matches
            } else {
                let delta = score.confidence - bestScore.confidence
                if abs(delta) <= 0.05 { take = option.isPrimary && !best.isPrimary }
                else { take = delta > 0 }
            }
            if take {
                best = option
                bestScore = score
            }
        }
        return best
    }

    /// A short fragment is not scored. A tie then stays with the meeting language.
    private static func languageScore(text: String, languageID: String) -> (matches: Bool, confidence: Double) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 8 else { return (false, 0) }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(trimmed)
        guard let dominant = recognizer.dominantLanguage else { return (false, 0) }
        let code = Locale(identifier: languageID).language.languageCode?.identifier ?? languageID
        let hypotheses = recognizer.languageHypotheses(withMaximum: 8)
        let matches = languageMatches(dominant, code: code)
        let confidence = hypotheses[dominant] ?? 0
        if matches { return (true, confidence) }
        let laneConfidence = hypotheses.first { languageMatches($0.key, code: code) }?.value ?? 0
        return (false, laneConfidence)
    }

    private static func languageMatches(_ language: NLLanguage, code: String) -> Bool {
        let raw = language.rawValue
        if raw == code { return true }
        if raw.hasPrefix(code + "-") { return true }
        if code.hasPrefix(raw + "-") { return true }
        return false
    }

    private static func pickLog(_ pick: Pick) -> String {
        let confidence = String(format: "%.2f", pick.confidence)
        let spoken = pick.text.count > 80 ? String(pick.text.prefix(80)) : pick.text
        if pick.opponents.isEmpty {
            return "pick \(pick.label) \(confidence) \"\(spoken)\" alone"
        }
        let others = pick.opponents.map { opponent in
            let otherConfidence = String(format: "%.2f", opponent.confidence)
            let other = opponent.text.count > 80 ? String(opponent.text.prefix(80)) : opponent.text
            return "\(opponent.label) \(otherConfidence) \"\(other)\""
        }.joined(separator: ", ")
        return "pick \(pick.label) \(confidence) \"\(spoken)\" over \(others)"
    }

    // MARK: - Model assets

    private func resolveLocale(_ requested: Locale) async throws -> Locale {
        let supported = await SpeechTranscriber.supportedLocales
        guard let resolved = SpeechLocaleResolver.resolve(requested, supported: supported) else {
            throw TranscriberError.localeNotSupported(requested.identifier(.bcp47))
        }
        return resolved
    }

    private func ensureModelsInstalled(_ modules: [any SpeechModule]) async throws {
        // Returns nil when the required assets are already installed.
        if let request = try await AssetInventory.assetInstallationRequest(supporting: modules) {
            onStatus?("installing speech assets")
            try await request.downloadAndInstall()
        }
    }

    // MARK: - Format conversion

    /// Sends 20 ms PCM chunks with an explicit, continuous audio timeline. This
    /// gives SpeechAnalyzer smaller scheduling units than the ~100 ms mic buffers
    /// AVAudioEngine commonly supplies on macOS.
    private func deliver(_ buffer: AVAudioPCMBuffer,
                         format: AVAudioFormat,
                         converter: inout AVAudioConverter?,
                         continuation: AsyncStream<AnalyzerInput>.Continuation,
                         timeline: inout Int64,
                         recordIngest: Bool) -> Bool {
        let conversionStart = CACurrentMediaTime()
        guard let converted = convert(buffer, to: format, converter: &converter) else {
            if recordIngest {
                TranscriptionDiagnostics.shared.recordIngest(
                    source: source,
                    audioDuration: 0,
                    conversionMS: (CACurrentMediaTime() - conversionStart) * 1_000,
                    failed: true
                )
            }
            return false
        }
        if recordIngest {
            let conversionMS = (CACurrentMediaTime() - conversionStart) * 1_000
            let duration = converted.format.sampleRate > 0
                ? Double(converted.frameLength) / converted.format.sampleRate
                : 0
            TranscriptionDiagnostics.shared.recordIngest(
                source: source,
                audioDuration: duration,
                conversionMS: conversionMS,
                failed: false
            )
        }
        yieldTimedChunks(converted, to: continuation, timeline: &timeline)
        return true
    }

    private func yieldTimedChunks(
        _ buffer: AVAudioPCMBuffer,
        to continuation: AsyncStream<AnalyzerInput>.Continuation,
        timeline: inout Int64
    ) {
        let sampleRate = buffer.format.sampleRate
        guard sampleRate > 0 else { return }
        let chunkFrames = max(1, AVAudioFrameCount(sampleRate * 0.020))
        var offset: AVAudioFrameCount = 0

        while offset < buffer.frameLength {
            let count = min(chunkFrames, buffer.frameLength - offset)
            guard let chunk = Self.copyFrames(from: buffer, offset: offset, count: count) else {
                TranscriptionDiagnostics.shared.recordCaptureFailure(
                    source: source, reason: "chunk_copy_failed")
                return
            }
            let startTime = CMTime(
                value: timeline,
                timescale: CMTimeScale(sampleRate.rounded())
            )
            continuation.yield(AnalyzerInput(buffer: chunk, bufferStartTime: startTime))
            timeline += Int64(count)
            offset += count
        }
    }

    private func convert(_ buffer: AVAudioPCMBuffer,
                         to format: AVAudioFormat,
                         converter: inout AVAudioConverter?) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }

        if converter == nil || converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: format)
        }
        guard let converter else { return nil }

        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }

        var consumed = false
        var conversionError: NSError?
        converter.convert(to: output, error: &conversionError) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        if conversionError != nil { return nil }
        return output
    }

    private static func copyFrames(
        from source: AVAudioPCMBuffer,
        offset: AVAudioFrameCount,
        count: AVAudioFrameCount
    ) -> AVAudioPCMBuffer? {
        guard count > 0,
              offset + count <= source.frameLength,
              let destination = AVAudioPCMBuffer(
                pcmFormat: source.format,
                frameCapacity: count
              )
        else { return nil }

        destination.frameLength = count
        let bytesPerFrame = Int(source.format.streamDescription.pointee.mBytesPerFrame)
        guard bytesPerFrame > 0 else { return nil }
        let sourceBuffers = UnsafeMutableAudioBufferListPointer(source.mutableAudioBufferList)
        let destinationBuffers = UnsafeMutableAudioBufferListPointer(
            destination.mutableAudioBufferList)
        guard sourceBuffers.count == destinationBuffers.count else { return nil }

        let byteOffset = Int(offset) * bytesPerFrame
        let byteCount = Int(count) * bytesPerFrame
        for index in sourceBuffers.indices {
            guard let sourceData = sourceBuffers[index].mData,
                  let destinationData = destinationBuffers[index].mData,
                  byteOffset + byteCount <= Int(sourceBuffers[index].mDataByteSize)
            else { return nil }
            memcpy(
                destinationData,
                sourceData.advanced(by: byteOffset),
                byteCount
            )
            destinationBuffers[index].mDataByteSize = UInt32(byteCount)
        }
        return destination
    }

    // MARK: - Volatile result coalescing

    private func queueVolatile(_ text: String, receivedUptime: TimeInterval) {
        updateLock.lock()
        volatileGeneration &+= 1
        let generation = volatileGeneration
        volatileFlushTask?.cancel()
        volatileFlushTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return
            }
            self?.deliverVolatile(
                text,
                receivedUptime: receivedUptime,
                generation: generation
            )
        }
        updateLock.unlock()
    }

    private func deliverVolatile(
        _ text: String,
        receivedUptime: TimeInterval,
        generation: Int
    ) {
        updateLock.lock()
        guard generation == volatileGeneration else {
            updateLock.unlock()
            return
        }
        volatileFlushTask = nil
        updateLock.unlock()
        onUpdate?(text, false, receivedUptime)
    }

    private func cancelPendingVolatile() {
        updateLock.lock()
        volatileGeneration &+= 1
        volatileFlushTask?.cancel()
        volatileFlushTask = nil
        updateLock.unlock()
    }

    private static func seconds(_ time: CMTime) -> TimeInterval? {
        guard time.isNumeric else { return nil }
        let seconds = CMTimeGetSeconds(time)
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    private func rememberSpan(_ range: CMTimeRange) {
        guard let start = Self.seconds(range.start),
              let end = Self.seconds(range.end),
              end > start else {
            audioSpan = nil
            return
        }
        audioSpan = (start, end)
    }
}

@Generable
private struct LineRewrite {
    @Guide(description: "One transcript line. Keep the anchor sentences. Add a provided phrase, or an ending the other lines agree on. Do not write a language name.")
    var line: String
}

private enum LaneJudge {
    static func rewrite(base: String,
                        anchor: String,
                        others: [(label: String, text: String)],
                        phrases: [(label: String, text: String)]) async -> String? {
        let trimmedAnchor = anchor.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAnchor.isEmpty else { return nil }
        guard !others.isEmpty || !phrases.isEmpty else { return nil }
        let line = await withTaskGroup(of: String?.self) { group in
            group.addTask {
                await ask(base: base, anchor: trimmedAnchor, others: others, phrases: phrases)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        let text = line?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : text
    }

    private static func ask(base: String,
                            anchor: String,
                            others: [(label: String, text: String)],
                            phrases: [(label: String, text: String)]) async -> String? {
        let instructions: String
        if phrases.isEmpty {
            instructions = """
            You write one transcript line. The anchor is the base-language sentence and already has every clause that recorder heard.
            Keep every sentence in the anchor, in the same order. Do not drop or shorten it.
            Append an ending only when at least two of the other lines heard those extra words.
            Do not add words that only one line heard. Do not invent anything.
            If no ending qualifies, repeat the anchor unchanged.
            """
        } else {
            instructions = """
            You write one transcript line from the anchor and the phrases. Use no other words.
            Keep every sentence in the anchor, in the same order.
            Add each phrase once, after the anchor.
            Do not write a language name. Do not invent anything.
            """
        }
        var prompt = "Anchor:\n\(anchor)\n"
        if phrases.isEmpty {
            prompt = "Base language: \(base)\nAnchor:\n\(anchor)\n\nFull lines from the same moment:\n"
            for other in others {
                prompt += "\(other.label): \(other.text)\n"
            }
        } else {
            prompt += "\nPhrases to add:\n"
            for phrase in phrases {
                prompt += "\(phrase.text)\n"
            }
        }
        let session = LanguageModelSession(instructions: instructions)
        let options = GenerationOptions(maximumResponseTokens: phrases.isEmpty ? 120 : 220)
        guard let response = try? await session.respond(
            to: prompt,
            generating: LineRewrite.self,
            options: options
        ) else { return nil }
        return response.content.line
    }
}
