import Foundation
internal import TalkMateBridge

// AI Text Cleanup's rules are the desktop's: they live in `core/` (Rust) and are written once for
// every platform. Everything here only passes its call through the bridge. Change a rule in `core/`.

/// The sentence-sized text either side of the cursor that AI Text Cleanup sees. Whitespace touching
/// the cursor is kept so the document can be rebuilt exactly as it will read.
public struct CleanupContext: Equatable, Sendable {
    public let preceding: String
    public let following: String
    public init(preceding: String, following: String) {
        self.preceding = preceding
        self.following = following
    }
}

public enum ContextualCleanup {
    /// How far either side of the cursor the keyboard reads.
    public static let charactersPerSide = Int(cleanupContextCharacters())

    /// The text around the cursor, cut to the nearest sentence ending on each side. Nil when both
    /// sides are empty.
    public static func window(_ context: DocumentContext) -> CleanupContext? {
        cleanupWindow(before: context.before ?? "", after: context.after ?? "")
            .map { .init(preceding: $0.preceding, following: $0.following) }
    }

    /// Whether the full untrimmed text around the cursor (including any selection) holds private or
    /// omitted content that must not be sent to a cloud model.
    public static func isPrivate(before: String?, selected: String? = nil, after: String?) -> Bool {
        contextIsPrivate(before: before ?? "", selected: selected ?? "", after: after ?? "")
    }

    /// The text around the cursor for one-pass cloud audio dictation (such as GPT-Realtime-2.1).
    /// Respects the pre-truncation privacy flag captured on the original draft (including selection)
    /// and rechecks the context before sentence trimming.
    public static func realtimeWindow(_ context: DocumentContext) -> CleanupContext? {
        if context.isPrivate == true || isPrivate(before: context.before, after: context.after) {
            return nil
        }
        return window(context)
    }
}

extension ComputerStatus {
    public func cleanupInstructions(_ prompt: String, style: CleanupStyle) -> String {
        guard !customizedParts.isEmpty else { return prompt }
        return serverCleanupInstructions(prompt: prompt, style: style.bridged,
                                         defaults: cleanupDefaults, customized: customizedParts)
    }
}

public enum CleanupPrompt {
    public static func instructions(for settings: DictationSettings) -> String {
        chatCleanupInstructions(style: settings.style.bridged,
                                format: settings.format == .email ? .email : .general)
    }

    /// Locked one-pass audio dictation and cleanup instructions (for models like GPT-Realtime-2.1).
    public static func audioInstructions(for settings: DictationSettings, context: CleanupContext?) -> String {
        audioCleanupInstructions(
            style: settings.style.bridged,
            format: settings.format == .email ? .email : .general,
            vocabulary: settings.vocabulary.map(\.term) + settings.shortcuts.map(\.phrase),
            window: context.map { .init(preceding: $0.preceding, following: $0.following) }
        )
    }

    /// Cleans a reply produced under `audioInstructions`, removing echoed tags and cursor overlap.
    public static func audioText(_ reply: String, context: CleanupContext?) -> String {
        audioCleanupText(
            reply: reply,
            window: context.map { .init(preceding: $0.preceding, following: $0.following) }
        )
    }

    /// The text that ends the model's turn.
    public static let endMarker = cleanupTurnEndMarker()

    /// The prompt up to the transcript, the same for every dictation in `style`, so cleanup can
    /// evaluate it while the person is still speaking.
    public static func prefix(style: CleanupStyle, model: CleanupModel) -> String {
        cleanupPromptPrefix(model: model.bridged, style: style.bridged)
    }
}

/// One live stream. Only local models with a prefix cache can use this.
public final class LiveCleanup: Sendable {
    private let prefix = LiveCleanupPrefix()

    public init() {}

    public func marked(_ snapshot: String) -> String? {
        prefix.update(snapshot: snapshot)
    }

    public static func prompt(_ marked: String, settings: DictationSettings, context: CleanupContext?) -> String? {
        guard settings.cleanup, !settings.cleanupModel.isCustom else { return nil }
        return cleanupReadAhead(marked: TranscriptRules.apply(marked, settings: settings),
                                settings: CleanupPipeline.options(settings),
                                window: context.map { .init(preceding: $0.preceding, following: $0.following) })
    }
}

/// How a model turn ended: finished with its text, out of room in the model's context, or stopped
/// for growing well past the text it cleans (see `CleanupPipeline.replyTokenLimit`).
public enum CleanupCompletion: Equatable, Sendable {
    case finished(String)
    case contextLimit
    case ranOn
}

/// AI Text Cleanup around the model, which `complete` runs: it generates the model's turn after a
/// prompt, drafting from the text being cleaned, and ends early once `finished` accepts the text
/// so far. `replySource` is the text the reply should hold, which bounds its length.
///
/// What the model is shown, how its reply is checked and what happens when it cannot be trusted
/// are decided in `core/`, as on the desktop.
public enum CleanupPipeline {
    public typealias Complete = (_ prompt: String, _ draftSource: String, _ replySource: String,
                                 _ finished: (String) -> Bool) throws -> CleanupCompletion

    fileprivate static func options(_ settings: DictationSettings, template: ImportedModel? = nil) -> CleanupSettings {
        CleanupSettings(model: settings.cleanupModel.bridged, promptStart: template?.prefix, promptEnd: template?.suffix,
                        style: settings.style.bridged, format: settings.format == .email ? .email : .general,
                        vocabulary: settings.vocabulary.map(\.term) + settings.shortcuts.map(\.phrase))
    }

    /// Cleans `raw`, continuing the document from the cursor when `context` is given. An error
    /// `complete` throws ends cleanup and is thrown on.
    public static func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                             template: ImportedModel? = nil, complete: Complete) throws -> (String, CleanupOutcome) {
        try withoutActuallyEscaping(complete) { complete in
            let runner = Runner(complete)
            let options = Self.options(settings, template: template)
            do {
                let cleaned = try cleanText(text: raw, settings: options,
                                            window: context.map { .init(preceding: $0.preceding, following: $0.following) },
                                            runner: runner)
                return (cleaned.text, outcome(cleaned.reason))
            } catch {
                throw runner.failure ?? error
            }
        }
    }

    /// Cleans `raw` with a chat model, such as the one a plan gives the Connected Computer. `reply`
    /// asks the model for its answer to `input` under `instructions`; an error it throws ends
    /// cleanup and is thrown on. The settings' cleanup model plays no part.
    public static func clean(_ raw: String, settings: DictationSettings, context: CleanupContext?,
                             chat reply: (_ instructions: String, _ input: String) throws -> String) throws -> (String, CleanupOutcome) {
        try withoutActuallyEscaping(reply) { reply in
            let runner = ChatReplies(reply)
            do {
                let cleaned = try cleanTextWithChat(text: raw, style: settings.style.bridged,
                                                    format: settings.format == .email ? .email : .general,
                                                    vocabulary: settings.vocabulary.map(\.term) + settings.shortcuts.map(\.phrase),
                                                    window: context.map { .init(preceding: $0.preceding, following: $0.following) },
                                                    runner: runner)
                return (cleaned.text, outcome(cleaned.reason))
            } catch {
                throw runner.failure ?? error
            }
        }
    }

    private static func outcome(_ reason: CleanupReason) -> CleanupOutcome {
        switch reason {
        case .cleaned: .cleaned
        case .truncated: .truncated
        case .invalidOutput: .invalidOutput
        case .vocabularyLost: .protectedTermLost
        }
    }

    /// The most tokens a reply may hold, for `sourceTokens` tokens of text to clean. A model that
    /// loops repeats itself up to its context limit; this stops it early instead.
    public static func replyTokenLimit(_ sourceTokens: Int) -> Int {
        Int(cleanupReplyTokenLimit(sourceTokens: UInt64(sourceTokens)))
    }
}

/// Hands each model turn `core/` asks for to the app's `complete`, and keeps the error it throws:
/// only a plain failure crosses the bridge.
private final class Runner: ModelRunner, @unchecked Sendable {
    private let run: CleanupPipeline.Complete
    private(set) var failure: (any Error)?

    init(_ run: @escaping CleanupPipeline.Complete) { self.run = run }

    func complete(prompt: String, draftSource: String, replySource: String, watch: TurnWatch?) throws -> TurnEnd {
        do {
            switch try run(prompt, draftSource, replySource, { watch?.resumed(reply: $0) ?? false }) {
            case .finished(let text): return .finished(text: text)
            case .contextLimit: return .contextLimit
            case .ranOn: return .ranOn
            }
        } catch {
            failure = error
            throw RunnerError.Failed
        }
    }
}

/// Hands the chat turn `core/` asks for to the app's `reply`, and keeps the error it throws.
private final class ChatReplies: ChatRunner, @unchecked Sendable {
    private let run: (String, String) throws -> String
    private(set) var failure: (any Error)?

    init(_ run: @escaping (String, String) throws -> String) { self.run = run }

    func reply(instructions: String, input: String) throws -> String {
        do { return try run(instructions, input) }
        catch {
            failure = error
            throw RunnerError.Failed
        }
    }
}

private extension CleanupModel {
    var bridged: TalkMateBridge.CleanupModel {
        switch self {
        case .miniDictate: .miniDictate01
        case .precise: .s1Mini
        case .lite: .emberon2
        case .custom: .custom
        }
    }
}

private extension CleanupStyle {
    var bridged: TalkMateBridge.CleanupStyle {
        switch self {
        case .semiCasual: .semiCasual
        case .semiFormal: .semiFormal
        case .formal: .formal
        }
    }
}
