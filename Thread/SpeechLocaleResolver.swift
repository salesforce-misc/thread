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
import Speech

/// Picks an on-device speech model for a locale that may not have one.
///
/// English (Netherlands) is a common Mac setting with no exact model. The
/// microphone and the meeting audio must resolve to the same locale, so this
/// stays a pure function of its inputs. Apple's equivalent-locale helper is
/// not used: it has returned a different English on repeated calls.
enum MeetingLanguageSetting {
    static let key = "meeting.language"

    /// Empty means the Mac’s language. A stored value is a language identifier.
    static var locale: Locale {
        let raw = UserDefaults.standard.string(forKey: key)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return locale(for: raw)
    }

    static func locale(for stored: String) -> Locale {
        let raw = stored.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.isEmpty { return .current }
        return Locale(identifier: raw)
    }

    /// Glossary and filler words apply for English only.
    static func isEnglish(_ stored: String) -> Bool {
        locale(for: stored).language.languageCode?.identifier == "en"
    }

    static var isEnglish: Bool {
        isEnglish(UserDefaults.standard.string(forKey: key) ?? "")
    }

    /// Name of the default language, for the built-in notes summary.
    static var summaryLanguageName: String {
        let code = locale.language.languageCode?.identifier ?? "en"
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }
}

enum SpeechLocaleResolver {
    /// English without a regional model prefers British, then US.
    private static let preferredRegions: [String: [String]] = [
        "en": ["GB", "US"],
    ]

    /// Exact language and region, then the preferred regions, then the
    /// language's usual region, then any same-language model. A different
    /// writing system is never a candidate.
    /// The on-device meeting models, sorted by the name shown in Settings.
    static func supportedChoices() async -> [(id: String, label: String)] {
        let locales = await SpeechTranscriber.supportedLocales
        return locales
            .map { locale in
                let id = locale.identifier(.bcp47)
                return (id, label(for: id))
            }
            .sorted { $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending }
    }

    static func label(for identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        let code = locale.language.languageCode?.identifier ?? identifier
        let language = Locale.current.localizedString(forLanguageCode: code) ?? identifier
        let regionCode = locale.language.region?.identifier ?? locale.region?.identifier
        guard let regionCode,
              let region = Locale.current.localizedString(forRegionCode: regionCode),
              !region.isEmpty else { return language }
        return "\(language) (\(region))"
    }

    /// "English" rather than "English (Canada)". Lane labels use this.
    static func shortName(for identifier: String) -> String {
        let locale = Locale(identifier: identifier)
        let code = locale.language.languageCode?.identifier ?? identifier
        return Locale.current.localizedString(forLanguageCode: code) ?? code
    }

    static func resolve(_ requested: Locale, supported: [Locale]) -> Locale? {
        guard let language = requested.language.languageCode?.identifier else { return nil }
        let script = likelyScript(of: requested.language)
        let candidates = supported
            .filter { locale in
                locale.language.languageCode?.identifier == language
                    && likelyScript(of: locale.language) == script
            }
            .sorted { $0.identifier(.bcp47) < $1.identifier(.bcp47) }
        guard !candidates.isEmpty else { return nil }

        func candidate(inRegion region: String?) -> Locale? {
            guard let region else { return nil }
            return candidates.first { $0.language.region?.identifier == region }
        }

        let requestedRegion = requested.language.region?.identifier ?? requested.region?.identifier
        if let exact = candidate(inRegion: requestedRegion) { return exact }
        for region in preferredRegions[language, default: []] {
            if let preferred = candidate(inRegion: region) { return preferred }
        }
        if let likely = candidate(inRegion: likelyRegion(ofLanguage: language, script: script)) {
            return likely
        }
        return candidates.first
    }

    private static func likelyRegion(ofLanguage language: String, script: String?) -> String? {
        let base = Locale.Language(
            languageCode: Locale.LanguageCode(language),
            script: script.map { Locale.Script($0) },
            region: nil
        )
        return Locale.Language(identifier: base.maximalIdentifier).region?.identifier
    }

    private static func likelyScript(of language: Locale.Language) -> String? {
        language.script?.identifier
            ?? Locale.Language(identifier: language.maximalIdentifier).script?.identifier
    }
}

/// Extra spoken languages for a note, on top of the meeting language.
/// Meeting models come first. Dictation models fill in languages those lack, such as Dutch.
enum NoteLanguages {
    static let maxCount = 3

    struct Choice: Identifiable, Hashable {
        let id: String
        let label: String
        /// True when this language has no meeting model and uses dictation instead.
        let dictation: Bool
    }

    static func lastUsed() -> [String] {
        let stored = UserDefaults.standard.stringArray(forKey: AppSettings.noteExtraLanguagesKey) ?? []
        return normalized(stored)
    }

    static func setLastUsed(_ ids: [String]) {
        UserDefaults.standard.set(normalized(ids), forKey: AppSettings.noteExtraLanguagesKey)
    }

    /// Stable BCP-47 ids, first-seen order, capped at `maxCount`.
    static func normalized(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in ids {
            let id = Locale(identifier: raw).identifier(.bcp47)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            out.append(id)
            if out.count == maxCount { break }
        }
        return out
    }

    static func choices() async -> [Choice] {
        let speech = await SpeechTranscriber.supportedLocales
        let speechLanguages = Set(speech.compactMap { $0.language.languageCode?.identifier })
        let dictationOnly = await DictationTranscriber.supportedLocales.filter { locale in
            guard let code = locale.language.languageCode?.identifier else { return false }
            return !speechLanguages.contains(code)
        }
        var byID: [String: Choice] = [:]
        for locale in speech {
            let id = locale.identifier(.bcp47)
            byID[id] = Choice(id: id, label: SpeechLocaleResolver.label(for: id), dictation: false)
        }
        for locale in dictationOnly {
            let id = locale.identifier(.bcp47)
            guard byID[id] == nil else { continue }
            byID[id] = Choice(id: id, label: SpeechLocaleResolver.label(for: id), dictation: true)
        }
        return byID.values.sorted {
            $0.label.localizedCaseInsensitiveCompare($1.label) == .orderedAscending
        }
    }
}
