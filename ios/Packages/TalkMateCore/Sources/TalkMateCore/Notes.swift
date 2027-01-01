import Foundation
internal import TalkMateBridge

/// A note: text the user keeps and edits later, as on the desktop. Its body is the editor's HTML,
/// so every format reads the same on both. iPhone keeps only the current text; the desktop also
/// keeps earlier versions.
public struct Note: Codable, Equatable, Sendable, Identifiable {
    /// Names the note on every device it syncs to.
    public let id: String
    public let html: String
    /// When it was made and last changed, as `SyncStamp.now` writes them.
    public let createdAt: String
    public let updatedAt: String

    public init(html: String, id: String = SyncStamp.newID(), createdAt: String = SyncStamp.now(), updatedAt: String? = nil) {
        self.id = id
        self.html = html
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    /// The user's edit of this note: the same note on every device, changed now. The same text is
    /// no edit.
    public func edited(html: String) -> Note {
        html == self.html ? self : Note(html: html, id: id, createdAt: createdAt, updatedAt: SyncStamp.now())
    }

    /// When the note last changed, for the list.
    public var updated: Date? {
        try? Date(updatedAt, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    }

    /// The note as the desktop sends it: the current text only. The format lives in `core/`.
    public var syncPayload: JSONValue {
        JSONValue(json: syncNotePayload(item: SyncedNote(id: id, html: html, createdAt: createdAt, updatedAt: updatedAt)))
    }

    /// The note the server filed under `syncID`, or nil when this version cannot read it.
    public init?(syncID: String, payload: JSONValue) {
        guard let item = syncReadNote(id: syncID, payload: payload.json) else { return nil }
        self.init(html: item.html, id: item.id, createdAt: item.createdAt, updatedAt: item.updatedAt)
    }
}

/// Plain-text views of a note's HTML, for titles, previews, search and the plain half of a copy.
/// They match the desktop's `noteText`, which reads the HTML with the browser, so they stay here.
public enum NoteText {
    /// Every block of the editor that carries text ends up in one of these (list items and quotes
    /// wrap paragraphs), so they are the note's lines in order.
    private static let lineTags: Set<String> = ["p", "h1", "h2", "h3", "h4", "h5", "h6", "pre"]

    /// The note's non-empty lines, in order.
    public static func lines(_ html: String) -> [String] {
        var lines: [String] = []
        /// The text of the line element being read, or nil between lines.
        var line: String?
        var rest = html[...]
        while let first = rest.first {
            if first == "<", let end = tagEnd(rest) {
                let tag = rest[rest.index(after: rest.startIndex)..<end]
                if lineTags.contains(tag.drop { $0 == "/" }.prefix { $0.isLetter || $0.isNumber }.lowercased()) {
                    if let text = line?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty { lines.append(text) }
                    line = tag.hasPrefix("/") ? nil : ""
                }
                rest = rest[rest.index(after: end)...]
            } else {
                let end = rest.dropFirst().firstIndex(of: "<") ?? rest.endIndex
                line?.append(decoded(rest[..<end]))
                rest = rest[end...]
            }
        }
        return lines
    }

    /// The title is the first line; the preview is the lines after it, with a dot between them.
    /// The search text is every line, lowercased and joined by spaces, so a search matches across lines.
    public static func summary(_ html: String) -> (title: String, preview: String, searchText: String) {
        let lines = lines(html)
        return (lines.first ?? "", lines.dropFirst().joined(separator: " · "), lines.joined(separator: " ").lowercased())
    }

    /// The note as plain text, a line per block.
    public static func plainText(_ html: String) -> String { lines(html).joined(separator: "\n") }

    /// Dictated plain text as editor HTML: one paragraph per line, with markup characters escaped so
    /// the text shows exactly as dictated. The rule is the desktop's and lives in `core/`.
    public static func html(fromPlainText text: String) -> String { noteHtmlFromPlainText(text: text) }

    /// The `>` that closes the tag `text` starts with, skipping any inside a quoted attribute.
    private static func tagEnd(_ text: Substring) -> Substring.Index? {
        var quote: Character?
        for index in text.indices {
            let character = text[index]
            if let open = quote {
                if character == open { quote = nil }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character == ">" {
                return index
            }
        }
        return nil
    }

    private static let entities: [Substring: String] = ["amp": "&", "lt": "<", "gt": ">", "quot": "\"", "apos": "'", "nbsp": "\u{A0}"]

    /// Text between tags with its character references read.
    private static func decoded(_ text: Substring) -> String {
        guard text.contains("&") else { return String(text) }
        var result = ""
        var rest = text
        while let start = rest.firstIndex(of: "&") {
            result += rest[..<start]
            let after = rest[rest.index(after: start)...]
            guard let end = after.prefix(10).firstIndex(of: ";") else {
                result.append("&")
                rest = after
                continue
            }
            let name = after[..<end]
            if let known = entities[name] {
                result += known
            } else if name.hasPrefix("#"), let scalar = scalar(name.dropFirst()) {
                result.unicodeScalars.append(scalar)
            } else {
                result.append("&")
                rest = after
                continue
            }
            rest = after[after.index(after: end)...]
        }
        return result + rest
    }

    private static func scalar(_ number: Substring) -> Unicode.Scalar? {
        let value = number.first == "x" || number.first == "X" ? UInt32(number.dropFirst(), radix: 16) : UInt32(number)
        return value.flatMap(Unicode.Scalar.init)
    }
}

/// What the Notes list shows for each note. A note's HTML is read again only when the note changes,
/// so saving one note while the user types does not read them all.
public final class NoteSummaries {
    public struct Row {
        public let title: String
        public let preview: String
        public let searchText: String
        public let updated: Date?
    }

    private var kept: [String: (note: Note, row: Row)] = [:]
    var keptIDs: Set<String> { Set(kept.keys) }

    public init() {}

    /// A row for each of `notes`, in order. Notes no longer listed are forgotten.
    public func rows(_ notes: [Note]) -> [(id: String, row: Row)] {
        var current: [String: (note: Note, row: Row)] = [:]
        current.reserveCapacity(notes.count)
        defer { kept = current }
        return notes.map { note in
            let row = if let known = kept[note.id], known.note == note { known.row } else { Self.row(note) }
            current[note.id] = (note, row)
            return (note.id, row)
        }
    }

    private static func row(_ note: Note) -> Row {
        let (title, preview, searchText) = NoteText.summary(note.html)
        return Row(title: title, preview: preview, searchText: searchText, updated: note.updated)
    }
}
