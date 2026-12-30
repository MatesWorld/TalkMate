import Foundation
import Testing
@testable import TalkMateCore

@Suite("DictationDraft")
struct DictationDraftTests {
    let document = UUID()

    private func field(_ selection: String? = nil) -> DictationDraft.Field {
        .init(document: document, before: "👨‍👨‍👦 café ", selection: selection, after: " tomorrow")
    }

    private func marked(_ text: String, before: String = "👨‍👨‍👦 café ", after: String = " tomorrow") -> DictationDraft.Field {
        .init(document: document, before: before + text, selection: nil, after: after)
    }

    @Test func aWindowCutWithoutAFreshTailDoesNotResetStableWords() throws {
        let draft = DictationDraft(field())
        let windows = [SpeechSeams.Span(text: "first")]
        _ = draft.preview("first second third", milliseconds: 35_000, in: field())
        for tail: String? in [nil, "", " "] {
            let stale = DictationDraft.reading(windows: windows, completedWindow: true, needsTail: true, tail: tail)
            #expect(stale == nil)
        }
        let next = try #require(DictationDraft.reading(windows: windows, completedWindow: false,
                                                       needsTail: true, tail: "second third fourth"))
        let stable = draft.preview(next, milliseconds: 38_000, in: field())
        #expect(stable == "first second third")
        #expect(DictationDraft.reading(windows: windows, completedWindow: false, needsTail: false, tail: nil) == nil)
        #expect(DictationDraft.reading(windows: windows, completedWindow: true, needsTail: false, tail: nil) == "first")
    }

    @Test func stableWordsStopAndOneCommitWithoutSelectingText() throws {
        let draft = DictationDraft(field("old"))
        #expect(draft.preview("Try Open Whisper", milliseconds: 0, in: field("old")) == nil)
        let live = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: field("old")))
        #expect(live == "Try Open")
        #expect(draft.firstConfirmedAt == nil)
        let raw = try #require(draft.preview("Try Open Whisper", milliseconds: nil, in: marked(live)))
        let first = try #require(draft.firstConfirmedAt)
        #expect(draft.preview("late reply", milliseconds: 800, in: marked(raw)) == nil)
        #expect(draft.finish(in: marked(raw)))
        #expect(!draft.finish(in: marked(raw)))
        #expect(draft.firstConfirmedAt == first)
        let final = marked("Try OpenWhispr")
        #expect(draft.awaitingCommit(for: "Try OpenWhispr", in: marked(raw)))
        #expect(!draft.awaitingCommit(for: "Try OpenWhispr", in: final))
        #expect(draft.confirms("Try OpenWhispr", in: final))
        #expect(!draft.confirms("Try OpenWhispr", in: marked(raw)))
    }

    @Test func unchangedFinalConfirmsImmediatelyAfterUnmark() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("Hello world", milliseconds: nil, in: field()))
        #expect(draft.matchesShown(raw))
        #expect(draft.finish(in: marked(raw)))
        #expect(!draft.awaitingCommit(for: raw, in: marked(raw)))
        #expect(draft.confirms(raw, in: marked(raw)))
        #expect(draft.confirms(raw, in: marked(raw), requireWholeText: true))
        #expect(!draft.confirms(raw, in: marked("Something else")))
    }

    @Test func noPartialBeforeStopOrFailedCleanup() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("👋🏽", milliseconds: nil, in: field()))
        #expect(draft.finish(in: marked(raw)))
    }

    @Test func invalidationIsPermanent() throws {
        for changed: DictationDraft.Field? in [
            nil,
            field(),
            marked("edited"),
            .init(document: UUID(), before: "👨‍👨‍👦 café raw", selection: nil, after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café ", selection: "raw", after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café raw", selection: nil, after: " today"),
            .init(document: document, before: "raw", selection: nil, after: " tomorrow"),
        ] {
            let draft = DictationDraft(field())
            let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
            #expect(draft.verify(marked(raw)))
            #expect(!draft.verify(changed))
            #expect(!draft.finish(in: marked(raw)))
            #expect(draft.cancel(in: marked(raw)) == nil)
        }
    }

    @Test func detectsDuplicatingHostOnEmptyAndNonEmptyFields() throws {
        for initialBefore in ["", "Hi "] {
            let start = DictationDraft.Field(document: document, before: initialBefore, selection: nil, after: nil)
            let draft = DictationDraft(start)
            _ = draft.preview("Try Open Whisper", milliseconds: 0, in: start)
            let first = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: start))
            let afterFirst = DictationDraft.Field(document: document, before: initialBefore + first, selection: nil, after: nil)
            let second = try #require(draft.preview("Try Open Whisper", milliseconds: nil, in: afterFirst))
            let duplicated = DictationDraft.Field(document: document, before: initialBefore + first + second, selection: nil, after: nil)
            #expect(!draft.verify(duplicated))
            #expect(!draft.active)
            #expect(!draft.finish(in: duplicated))
        }
    }

    @Test func fixedContextWindowTracksGrowingPreviewAndRejectsDuplication() throws {
        let prefix = "012345678901234567890123456789"
        let start = DictationDraft.Field(document: document, before: prefix, selection: nil, after: nil)
        let draft = DictationDraft(start)
        _ = draft.preview("first second third", milliseconds: 0, in: start)
        let first = try #require(draft.preview("first second third", milliseconds: 300, in: start))
        let clippedFirst = DictationDraft.Field(
            document: document,
            before: String((prefix + first).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(draft.verify(clippedFirst))
        let second = try #require(draft.preview("first second third", milliseconds: nil, in: clippedFirst))
        let clippedSecond = DictationDraft.Field(
            document: document,
            before: String((prefix + second).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(draft.verify(clippedSecond))
        let duplicated = DictationDraft.Field(
            document: document,
            before: String((prefix + first + second).suffix(prefix.count)),
            selection: nil,
            after: nil
        )
        #expect(!draft.verify(duplicated))
    }

    @Test func cancelRestoresOnlyTheOriginalSelection() throws {
        let draft = DictationDraft(field("🤝"))
        let raw = try #require(draft.preview("Hello", milliseconds: nil, in: field("🤝")))
        #expect(draft.cancel(in: marked(raw)) == "🤝")
        #expect(!draft.finish(in: marked(raw)))

        let emptyStart = DictationDraft(field())
        let emptyRaw = try #require(emptyStart.preview("Hello", milliseconds: nil, in: field()))
        #expect(emptyStart.cancel(in: marked(emptyRaw)) == "")
    }

    @Test func staleProxySnapshotDoesNotInvalidateAnIncomingMark() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
        #expect(!draft.verify(field()))
        #expect(draft.pending)
        #expect(draft.preview("more", milliseconds: nil, in: field()) == nil)
        #expect(draft.finish(in: marked(raw)))
        #expect(draft.awaitingCommit(for: "clean", in: marked(raw)))
        #expect(!draft.awaitingCommit(for: raw, in: marked(raw)))
    }

    @Test func ignoredFirstMarkOnlyFallsBackAtTheUnchangedOriginal() throws {
        for current in [field("old"), field("typed")] {
            let draft = DictationDraft(field("old"))
            _ = try #require(draft.preview("raw", milliseconds: nil, in: field("old")))
            draft.retirePendingMark(in: current)
            let inserted = draft.finish(in: current)
            #expect(draft.firstConfirmedAt == nil)
            #expect(inserted == (current == field("old")))
            if inserted { #expect(!draft.marked) }
        }
    }

    @Test func boundedContextConfirmsInsertionButNeverSendsAnUnverifiedPrefix() {
        let draft = DictationDraft(field())
        let lastLine = DictationDraft.Field(document: document, before: "second", selection: nil, after: " tomorrow")
        #expect(draft.confirms("first\nsecond", in: lastLine))
        #expect(!draft.confirms("first\nsecond", in: lastLine, requireWholeText: true))
        #expect(draft.confirms("second", in: lastLine, requireWholeText: true))
        #expect(!draft.confirms("unrelated", in: lastLine))
    }

    @Test func disappearanceRestoresInFlightMarksOnlyAtKnownStates() throws {
        let first = DictationDraft(field("original"))
        _ = try #require(first.preview("raw", milliseconds: nil, in: field("original")))
        #expect(first.cancel(in: field("original")) == "original")
        #expect(first.cancel(in: field("original")) == nil)

        for changed in [false, true] {
            let draft = DictationDraft(field("original"))
            let old = try #require(draft.preview("early", milliseconds: nil, in: field("original")))
            _ = try #require(draft.preview("later", milliseconds: nil, in: marked(old)))
            let restored = draft.cancel(in: marked(changed ? "user edit" : old))
            #expect(restored == (changed ? nil : "original"))
        }
    }

    @Test func confirmsWholeOrClippedHostWindowsWithoutSendingPartialText() throws {
        let start = DictationDraft.Field(document: document, before: "Hi Sam.", selection: nil, after: nil)
        let draft = DictationDraft(start)
        _ = try #require(draft.preview("preview", milliseconds: nil, in: start))
        for (text, before) in [(" See you.", "See you."), ("Hello\nworld", "\nworld"), ("Hello\n", "\n"), ("Hello\n", "")] {
            let current = DictationDraft.Field(document: document, before: before, selection: nil, after: nil)
            #expect(draft.confirms(text, in: current))
            #expect(!draft.confirms(text, in: current, requireWholeText: true))
        }
        let expanded = DictationDraft.Field(document: document, before: "Earlier. Hi Sam. See you.", selection: nil, after: nil)
        #expect(draft.confirms(" See you.", in: expanded, requireWholeText: true))
        let edited = DictationDraft.Field(document: document, before: "Earlier. Hi Ann. See you.", selection: nil, after: nil)
        #expect(!draft.confirms(" See you.", in: edited))
    }

    @Test func currentLineReadbackAfterNewlineKeepsDraftActive() throws {
        let start = DictationDraft.Field(document: document, before: "First paragraph\n", selection: nil, after: nil)
        let draft = DictationDraft(start)
        let first = try #require(draft.preview("Hi", milliseconds: nil, in: start))
        // Host returns only the current line after the newline, shorter than original.before.
        let currentLine = DictationDraft.Field(document: document, before: first, selection: nil, after: nil)
        #expect(draft.verify(currentLine))
        #expect(draft.active)
        #expect(draft.finish(in: currentLine))
    }

    @Test func cloudDeltasCannotBecomeFinalByAccident() throws {
        var live = LiveTranscript()
        _ = try live.update(["type": "conversation.item.input_audio_transcription.delta", "delta": "Try Open"], provider: .openai, ended: false)
        #expect(live.preview == "Try Open")
        #expect(live.text.isEmpty)
        _ = try live.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": "Try OpenWhispr"], provider: .openai, ended: true)
        #expect(live.preview == live.text)
    }
}
