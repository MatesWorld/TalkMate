import Testing
@testable import TalkMateCore

@Test func aNotesLinesAreItsTextBlocksInOrder() {
    // As the desktop's editor writes a heading, a list, a checklist, a quote, a link and code.
    let html = """
    <h1>Trip &amp; plans</h1><p>Book <strong>flights</strong> by <a target="_blank" href="https://a.b/?x=1>2">Friday</a></p>\
    <ul><li><p>Tent</p></li><li><p></p></li></ul>\
    <ul data-type="taskList"><li data-checked="true" data-type="taskItem"><label><input type="checkbox" checked="checked"><span></span></label><div><p>Passport</p></div></li></ul>\
    <blockquote><p>5 &lt; 6&nbsp;</p></blockquote><pre><code>let a = 1\nlet b = 2</code></pre><p>caf&#233; &#x2713; R&D</p><hr>
    """
    #expect(NoteText.lines(html) == ["Trip & plans", "Book flights by Friday", "Tent", "Passport", "5 < 6", "let a = 1\nlet b = 2", "café ✓ R&D"])
    let summary = NoteText.summary(html)
    #expect(summary.title == "Trip & plans")
    #expect(summary.preview.hasPrefix("Book flights by Friday · Tent · Passport"))
    // Search still matches across lines.
    #expect(summary.searchText.contains("friday tent passport"))
    #expect(NoteText.summary("<p></p>").title.isEmpty)
}

@Test func noteRowsFollowEveryChangeAndForgetDeletedNotes() {
    func note(_ id: String, _ html: String, _ second: Int = 0) -> Note {
        Note(html: html, id: id, createdAt: "2026-11-01T00:00:00.000Z", updatedAt: "2026-11-01T00:00:0\(second).000Z")
    }
    let summaries = NoteSummaries()
    // Each list is read with what the one before left behind.
    let lists = [
        [note("a", "<p>One</p><p>Two</p>"), note("b", "<p>Café 👋</p>"), note("c", "")],
        // An edit moves its note to the top.
        [note("b", "<p>Café</p><p>noir</p>", 1), note("a", "<p>One</p><p>Two</p>"), note("c", "")],
        // Only the text or only the date changed.
        [note("b", "<p>Tea</p>", 1), note("a", "<p>One</p><p>Two</p>", 2), note("c", "")],
        // Deleted, then back with other text.
        [note("a", "<p>One</p><p>Two</p>", 2)],
        [note("c", "<p>Back</p>"), note("b", "<p>Tea</p>", 1)],
        []
    ]
    for list in lists + lists.reversed() {
        let rows = summaries.rows(list)
        #expect(rows.map(\.id) == list.map(\.id))
        for (note, item) in zip(list, rows) {
            let (title, preview, searchText) = NoteText.summary(note.html)
            #expect((item.row.title, item.row.preview, item.row.searchText) == (title, preview, searchText))
            #expect(item.row.updated == note.updated)
        }
        #expect(summaries.keptIDs == Set(list.map(\.id)))
    }
}

@Test func dictatedTextBecomesAParagraphPerLine() {
    #expect(NoteText.html(fromPlainText: "Use a < b & c > d\r\n\nNext line\n") == "<p>Use a &lt; b &amp; c &gt; d</p><p></p><p>Next line</p>")
    #expect(NoteText.html(fromPlainText: "").isEmpty)
    #expect(NoteText.plainText(NoteText.html(fromPlainText: "One\nTwo <b>")) == "One\nTwo <b>")
}

@Test func aNoteSyncsInTheDesktopsFormat() {
    let note = Note(html: "<p>Hi</p>", id: "a", createdAt: "2026-11-01T00:00:00.000Z")
    #expect(note.syncPayload == .object(["id": .string("a"), "html": .string("<p>Hi</p>"),
                                         "createdAt": .string("2026-11-01T00:00:00.000Z"), "updatedAt": .string("2026-11-01T00:00:00.000Z")]))
    #expect(Note(syncID: "a", payload: note.syncPayload) == note)
    #expect(Note(syncID: "a", payload: .object(["id": .string("a")])) == nil)
    // The same text is no edit; new text changes the note now.
    #expect(note.edited(html: "<p>Hi</p>") == note)
    let edited = note.edited(html: "<p>Bye</p>")
    #expect(edited.id == "a" && edited.createdAt == note.createdAt && edited.updatedAt > note.updatedAt)
    #expect(edited.updated != nil)
}
