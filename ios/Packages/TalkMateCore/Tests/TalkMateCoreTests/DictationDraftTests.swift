import Foundation
import Testing
@testable import TalkMateCore

@Suite("DictationDraft")
struct DictationDraftTests {
    let document = UUID()

    private func field(_ selection: String? = nil) -> DictationDraft.Field {
        .init(document: document, before: "👨‍👨‍👦 café ", selection: selection, after: " tomorrow")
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

    @Test func stableWordsStopAndOneCommit() throws {
        let draft = DictationDraft(field("old"))
        #expect(draft.preview("Try Open Whisper", milliseconds: 0, in: field("old")) == nil)
        let live = try #require(draft.preview("Try Open Whisper", milliseconds: 300, in: field("old")))
        #expect(live == "Try Open")
        #expect(draft.firstConfirmedAt == nil)
        let raw = try #require(draft.preview("Try Open Whisper", milliseconds: nil, in: field(live)))
        let first = try #require(draft.firstConfirmedAt)
        #expect(draft.preview("late reply", milliseconds: 800, in: field(raw)) == nil)
        #expect(draft.finish(in: field(raw)))
        #expect(!draft.finish(in: field(raw)))
        #expect(draft.firstConfirmedAt == first)
        let final = DictationDraft.Field(document: document, before: "👨‍👨‍👦 café Try OpenWhispr", selection: nil, after: " tomorrow")
        #expect(draft.confirms("Try OpenWhispr", in: final))
        #expect(!draft.confirms("Try OpenWhispr", in: field(raw)))
    }

    @Test func noPartialBeforeStopOrFailedCleanup() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("👋🏽", milliseconds: nil, in: field()))
        #expect(draft.finish(in: field(raw)))
    }

    @Test func invalidationIsPermanent() throws {
        for changed: DictationDraft.Field? in [
            nil, field(), field("edited"), .init(document: UUID(), before: "👨‍👨‍👦 café ", selection: "raw", after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café raw", selection: nil, after: " tomorrow"),
            .init(document: document, before: "👨‍👨‍👦 café ", selection: "raw", after: " today"),
        ] {
            let draft = DictationDraft(field())
            let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
            #expect(draft.verify(field(raw)))
            #expect(!draft.verify(changed))
            #expect(!draft.finish(in: field(raw)))
            #expect(draft.cancel(in: field(raw)) == nil)
        }
    }

    @Test func cancelRestoresOnlyTheOriginalSelection() throws {
        let draft = DictationDraft(field("🤝"))
        let raw = try #require(draft.preview("Hello", milliseconds: nil, in: field("🤝")))
        #expect(draft.cancel(in: field(raw)) == "🤝")
        #expect(!draft.finish(in: field(raw)))
    }

    @Test func staleProxySnapshotDoesNotInvalidateAnIncomingMark() throws {
        let draft = DictationDraft(field())
        let raw = try #require(draft.preview("raw", milliseconds: nil, in: field()))
        #expect(!draft.verify(field()))
        #expect(draft.pending)
        #expect(draft.preview("more", milliseconds: nil, in: field()) == nil)
        #expect(draft.finish(in: field(raw)))
        #expect(draft.awaitingCommit(in: field(raw)))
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

    @Test func disappearanceRestoresInFlightMarksOnlyAtKnownSelections() throws {
        let first = DictationDraft(field("original"))
        _ = try #require(first.preview("raw", milliseconds: nil, in: field("original")))
        #expect(first.cancel(in: field("original")) == "original")
        #expect(first.cancel(in: field("original")) == nil)

        for changed in [false, true] {
            let draft = DictationDraft(field("original"))
            let old = try #require(draft.preview("early", milliseconds: nil, in: field("original")))
            _ = try #require(draft.preview("later", milliseconds: nil, in: field(old)))
            let restored = draft.cancel(in: field(changed ? "user edit" : old))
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

    @Test func cloudDeltasCannotBecomeFinalByAccident() throws {
        var live = LiveTranscript()
        _ = try live.update(["type": "conversation.item.input_audio_transcription.delta", "delta": "Try Open"], provider: .openai, ended: false)
        #expect(live.preview == "Try Open")
        #expect(live.text.isEmpty)
        _ = try live.update(["type": "conversation.item.input_audio_transcription.completed", "transcript": "Try OpenWhispr"], provider: .openai, ended: true)
        #expect(live.preview == live.text)
    }
}
