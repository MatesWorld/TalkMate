import Foundation
internal import TalkMateBridge

// The text rules are the desktop's: they live in `core/` (Rust) and are written once for every
// platform. Each function here only passes its call through the bridge. Change a rule in `core/`.

/// Vocabulary, applied to the transcript after recognition, so it needs no second model.
public enum VocabularyMatcher {
    /// Terms handed to matching: vocabulary, then each Shortcut phrase, each with its
    /// misspellings, de-duplicated with the first spelling winning.
    public static func recognitionTerms(vocabulary: [VocabularyTerm], shortcuts: [VoiceShortcut]) -> [VocabularyTerm] {
        recognitionVocabulary(words: words(vocabulary), shortcuts: bridged(shortcuts)).map { VocabularyTerm($0.term, aliases: $0.aliases) }
    }

    /// Cleans spelling hints for online speech APIs that accept a keyword list.
    public static func speechKeywords(_ terms: [String]) -> [String] {
        TalkMateBridge.speechKeywords(terms: terms)
    }

    /// Cleans ISO language codes for online speech APIs that accept language hints.
    public static func speechLanguages(_ codes: [String]) -> [String] {
        TalkMateBridge.speechLanguages(codes: codes)
    }

    /// The whole pass over a transcript: spans spelled close to a saved term become it, then saved
    /// misspellings and capitals are written as saved. Runs before cleanup, so the cleanup model
    /// only ever sees the right word.
    public static func apply(_ base: String, vocabulary: [VocabularyTerm], shortcuts: [VoiceShortcut]) -> String {
        matchVocabulary(text: base, words: words(vocabulary), shortcuts: bridged(shortcuts))
    }

    private static func words(_ vocabulary: [VocabularyTerm]) -> [Word] {
        vocabulary.map { Word(term: $0.term, aliases: $0.aliases) }
    }
}

public enum SpokenFormatting {
    /// Writes out spoken numbers, punctuation, symbols and line breaks. Runs before cleanup.
    public static func apply(_ text: String) -> String {
        applySpokenFormatting(text: text)
    }
}

/// A transcript as AI Text Cleanup and History take it, the same for a dictation and for
/// Re-transcribe: saved words and Shortcut phrases spelled as saved, then, when it is on,
/// spoken formatting.
public enum TranscriptRules {
    public static func apply(_ transcript: String, settings: DictationSettings) -> String {
        let matched = VocabularyMatcher.apply(transcript, vocabulary: settings.vocabulary, shortcuts: settings.shortcuts)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard settings.spokenFormatting else { return matched }
        return SpokenFormatting.apply(matched).trimmingCharacters(in: .whitespaces)
    }
}

/// Learning Vocabulary from the user's edits to a dictation, by the rules the desktop
/// shares (`core/src/vocabulary/learning.rs`). The iPhone learns without asking.
public enum VocabularyLearning {
    /// The word an edited dictation teaches, when it has something to teach: as heard, as meant,
    /// and whether it is a new word (else a new misspelling of a saved one).
    public static func correction(in edit: DictationEditWatch.Edit, vocabulary: [VocabularyTerm],
                                  shortcuts: [VoiceShortcut]) -> (heard: String, term: String, newTerm: Bool)? {
        vocabularyCorrection(inserted: edit.inserted, corrected: edit.final, startsSentence: edit.startsSentence,
                             words: vocabulary.map { Word(term: $0.term, aliases: $0.aliases) }, shortcuts: bridged(shortcuts))
            .map { ($0.heardText, $0.term, $0.newTerm) }
    }

    /// Records one correction in the saved policy `state` (JSON; empty when none) at `now`.
    /// `learn` is true once the user made it twice within 30 days.
    public static func due(state: String, heard: String, term: String, now: Date) -> (learn: Bool, state: String) {
        let result = vocabularyLearningDue(state: state, heardText: heard, term: term, nowMs: Int64(now.timeIntervalSince1970 * 1000))
        return (result.learn, result.state)
    }

    /// `vocabulary` with the learned word: a new word with the heard form as its misspelling, or
    /// the heard form added to the saved word's misspellings. Misspellings are lowercase.
    public static func adding(heard: String, term: String, to vocabulary: [VocabularyTerm]) -> [VocabularyTerm] {
        let alias = heard.lowercased()
        var vocabulary = vocabulary
        if let index = vocabulary.firstIndex(where: { $0.term.lowercased() == term.lowercased() }) {
            let saved = vocabulary[index]
            guard !saved.aliases.contains(alias) else { return vocabulary }
            vocabulary[index] = saved.edited(term: saved.term, aliases: saved.aliases + [alias])
        } else {
            vocabulary.append(VocabularyTerm(term, aliases: [alias], addedFromSuggestion: true))
        }
        return vocabulary
    }
}

public enum InitialCasing {
    /// A dictation that continues a sentence starts in lowercase: after "I went out and", "Then came
    /// home" becomes "then came home". "I", names, saved words and Shortcut phrases
    /// (`protectedTerms`) keep their capital. `cleaned` is whether AI Text Cleanup wrote `text`; a
    /// raw transcript is corrected more narrowly. Runs after cleanup, before Shortcuts expand.
    public static func apply(_ text: String, cleaned: Bool, context: DocumentContext?, protectedTerms: [String]) -> String {
        correctInitialCasing(text: text, cleaned: cleaned, before: context?.before ?? "", after: context?.after ?? "",
                             protectedTerms: protectedTerms)
    }
}

public enum ShortcutExpander {
    /// Expands every Shortcut phrase, as whole words. Runs after cleanup.
    public static func expand(_ text: String, shortcuts: [VoiceShortcut]) -> String {
        expandVoiceShortcuts(text: text, shortcuts: bridged(shortcuts))
    }
}

public enum FullStop {
    /// The dictation as delivered: unchanged when it keeps its full stop, otherwise without the one
    /// it ends with ("。" and "।" included). "?", "!", an ellipsis and an abbreviation's own dot
    /// ("etc.", "8 p.m.") stay.
    public static func apply(_ text: String, keep: Bool) -> String {
        keep ? text : dropFinalFullStop(text: text)
    }
}

public enum DeliveredText {
    /// A dictation as it is delivered: first-word casing, then the full stop, then Shortcuts.
    /// `cleaned` is whether AI Text Cleanup wrote `text`. With End with full stop off, the final full
    /// stop is dropped only when nothing follows the cursor, so typing can continue the sentence; and
    /// before Shortcuts expand, so their text stays as written.
    public static func apply(_ text: String, cleaned: Bool, settings: DictationSettings, context: DocumentContext?) -> String {
        let keepFullStop = settings.fullStop || context?.after?.contains { !$0.isWhitespace } == true
        let protected = settings.vocabulary.map(\.term) + settings.shortcuts.map(\.phrase)
        let cased = InitialCasing.apply(text, cleaned: cleaned, context: context, protectedTerms: protected)
        return ShortcutExpander.expand(FullStop.apply(cased, keep: keepFullStop), shortcuts: settings.shortcuts)
    }
}

public enum InsertionFormatter {
    /// Structured fields receive the finished dictation without reading the surrounding text.
    public static func finalOnly(_ text: String, spoken: String? = nil, field: KeyboardFieldKind, locale: Locale = .current) -> String? {
        guard field.isNumberPad else { return text }
        let separator = field == .decimalPad ? KeyboardNumberPad.decimalSeparator(for: locale) : nil
        return numericDictation(spoken: spoken ?? text, text: text, decimalSeparator: separator)
    }

    /// `text` joined to the text either side of the cursor: spacing, and no punctuation doubled
    /// with what is already there. A side that can't be read counts as empty.
    public static func format(_ text: String, context: DocumentContext) -> String {
        formatInsertion(text: text, before: context.before ?? "", after: context.after ?? "")
    }
}

/// Joins the windows of a long recording into one transcript. A window transcribed on its own ends
/// in a full stop and the next starts with a capital, even when the cut fell mid-sentence. A
/// window's lookahead is the same audio transcribed with the speech after the cut (see
/// `SpeechWindow.lookahead`); it lends the window its punctuation and casing, never its words.
public enum SpeechSeams {
    /// One window of a recording, as transcribed.
    public struct Span: Sendable, Equatable {
        /// The window transcribed on its own. Its words are the transcript's.
        public var text: String
        /// The window transcribed with the speech that follows it, when there is one.
        public var lookahead: String?

        public init(text: String, lookahead: String? = nil) {
            self.text = text
            self.lookahead = lookahead
        }
    }

    public static func join(_ spans: [Span]) -> String {
        joinSpeechSpans(spans: spans.map { SpeechSpan(text: $0.text, lookahead: $0.lookahead) })
    }
}

private func bridged(_ shortcuts: [VoiceShortcut]) -> [Shortcut] {
    shortcuts.map { Shortcut(abbreviation: $0.phrase, replacement: $0.replacement, aliases: $0.aliases) }
}

/// A snapshot of the user's shortcuts. Only the text beside the cursor crosses the bridge per key.
public struct TypedShortcuts {
    private let matcher: KeyboardShortcuts?

    public init(_ shortcuts: [VoiceShortcut]) {
        matcher = shortcuts.isEmpty ? nil : KeyboardShortcuts(items: shortcuts.map(\.bridgeShortcut))
    }

    public struct Match: Equatable {
        public let typed: String
        public let replacement: String
    }

    public func match(before: String?, after: String?, selection: String?) -> Match? {
        guard selection?.isEmpty != false, let before, !before.isEmpty,
              let result = matcher?.find(before: before, after: after ?? "") else { return nil }
        return Match(typed: result.typed, replacement: result.replacement)
    }
}
