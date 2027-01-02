import Foundation
internal import TalkMateBridge

extension PersonalAPIChoice {
    /// Speech that includes cleanup takes precedence over a dormant cleanup selection.
    /// A connection added directly in Settings can write without changing dictation.
    public func writingProvider(connected: Bool, saved: Set<APIProvider>, pausedUntil: Date? = nil,
                                needsSignIn: Bool = false) -> CloudCleanup? {
        // Choose the account before checking readiness. Expiry or a usage
        // limit must not send a later edit to a different provider.
        if usesCombined, let speech { return saved.contains(speech) ? .api(speech) : nil }
        if let cleanup { return saved.contains(cleanup) ? .api(cleanup) : nil }
        if !chatGPT, let speech { return saved.contains(speech) ? .api(speech) : nil }
        if chatGPT || connected || needsSignIn {
            return connected && (pausedUntil ?? .distantPast) <= Date() ? .chatGPT : nil
        }
        return APIProvider.allCases.first(where: saved.contains).map(CloudCleanup.api)
    }
}

extension APIModels {
    public func forWriting(provider: String) -> [APIModel] {
        writingModels(provider: provider, offered: models.map(\.id), standard: standard.id).map(model)
    }
}

extension ComputerStatus {
    /// A selected account that stopped answering still owns the edit.
    public var hasWritingAccount: Bool { cleanup?.kind == "chat" }

    /// Paired API requests must use the owner's selected provider and model.
    /// Subscription requests can choose from that account's available models.
    public var writingChoice: (provider: String, models: [String?])? {
        guard let cleanup, cleanup.kind == "chat", cleanup.ready else { return nil }
        let source = text.first { $0.id == cleanup.provider }
        guard source?.ready != false else { return nil }
        if APIProvider(serverID: cleanup.provider) == nil, let models = source?.models {
            let choices = writingModels(provider: cleanup.provider, offered: models.map(\.id), standard: source?.defaultModel)
            if !choices.isEmpty { return (cleanup.provider, choices) }
        }
        return (cleanup.provider, [cleanup.model])
    }
}

/// Only explicit keyboard actions enter this path. The draft is a separate model input.
public enum WritingAction: Equatable, Sendable {
    case polish
    case rewrite(WritingPreset)
    case translate(String)

    public var label: String {
        switch self {
        case .polish: "Polishing"
        case .rewrite(let preset): preset.name
        case .translate(let language): language
        }
    }

    public var instructions: String {
        let task: String = switch self {
        case .polish:
            "Fix spelling, grammar, capitalization and punctuation only. Keep the wording and layout."
        case .rewrite(let preset): preset.prompt
        case .translate(let language):
            "Translate into \(language). Keep the tone, paragraph breaks and formatting."
        }
        return rewriteInstructions(task: task)
    }
}

public struct WritingPreset: Equatable, Sendable {
    public let name: String
    let prompt: String

    public static let all = rewritePresets().map { WritingPreset(name: $0.name, prompt: $0.prompt) }
}

/// A keyboard can replace a selection directly. Otherwise it can only safely
/// delete backwards from the caret, so never rewrite a prefix mid-sentence.
public struct WritingTarget: Equatable, Sendable {
    public let text: String
    public let deleteCount: Int
    public let before: String
    public let after: String
    public let document: UUID

    public enum Failure: String, Error {
        case empty = "Type or select text first"
        case select = "Select the text to change"
        case tooLong = "Select a shorter passage"
        case sensitive = "Can’t edit private text"
    }

    public init(document: UUID, before: String, selection: String, after: String) throws {
        guard !selection.isEmpty || after.isEmpty else { throw Failure.select }
        let source = selection.isEmpty ? before : selection
        guard !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw Failure.empty }
        guard source.count <= 6000 else { throw Failure.tooLong }
        // A password label may be just outside the selection. Check it locally;
        // only the selected passage is ever sent.
        guard !ContextualCleanup.isPrivate(before: "", selected: source, after: ""),
              selection.isEmpty || !ContextualCleanup.isPrivate(before: before, selected: selection, after: after)
        else { throw Failure.sensitive }
        text = source
        deleteCount = selection.isEmpty ? before.count : 0
        self.before = selection.isEmpty ? "" : before
        self.after = after
        self.document = document
    }

    public func replacement(_ reply: String) -> String? {
        let output = reply.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !output.isEmpty, output.count <= 12000, !output.contains("\0") else { return nil }
        let start = text.prefix(while: \.isWhitespace)
        let end = text.reversed().prefix(while: \.isWhitespace).reversed()
        return String(start) + output + String(end)
    }
}
