import Foundation

/// One Vocabulary entry: the user's canonical spelling plus the misspellings that always
/// become it. Mirrors the desktop `PersonalVocabularyEntry` term and aliases.
public struct VocabularyTerm: Codable, Equatable, Sendable {
    /// Names the entry on every device it syncs to.
    public let id: String
    public let term: String
    public let aliases: [String]
    /// True when the desktop learned the term from a correction instead of the user typing it. Kept
    /// so an edit here does not clear it on the desktop.
    public let addedFromSuggestion: Bool
    /// When it was added and last changed, as `SyncStamp.now` writes them.
    public let createdAt: String
    public let updatedAt: String

    public init(_ term: String, aliases: [String] = [], addedFromSuggestion: Bool = false, id: String = SyncStamp.newID(),
                createdAt: String = SyncStamp.now(), updatedAt: String? = nil) {
        self.id = id
        self.term = term
        self.aliases = aliases
        self.addedFromSuggestion = addedFromSuggestion
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// The user's edit of this entry: the same entry on every device, changed now.
    public func edited(term: String, aliases: [String]) -> VocabularyTerm {
        VocabularyTerm(term, aliases: aliases, addedFromSuggestion: addedFromSuggestion, id: id, createdAt: createdAt, updatedAt: SyncStamp.now())
    }

    private enum CodingKeys: String, CodingKey { case id, term, aliases, addedFromSuggestion, createdAt, updatedAt }

    /// Entries saved before sync existed load with a new id.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        term = try container.decode(String.self, forKey: .term)
        aliases = (try? container.decodeIfPresent([String].self, forKey: .aliases)) ?? []
        addedFromSuggestion = (try? container.decodeIfPresent(Bool.self, forKey: .addedFromSuggestion)) ?? false
        id = (try? container.decodeIfPresent(String.self, forKey: .id)) ?? SyncStamp.newID()
        createdAt = (try? container.decodeIfPresent(String.self, forKey: .createdAt)) ?? SyncStamp.now()
        updatedAt = (try? container.decodeIfPresent(String.self, forKey: .updatedAt)) ?? createdAt
    }
}
