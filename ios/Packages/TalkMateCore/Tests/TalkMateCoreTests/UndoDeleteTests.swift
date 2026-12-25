import Foundation
import Testing
@testable import TalkMateCore

/// Counts how often a delete really ran.
@MainActor private final class Runs {
    var count = 0
    func run() -> String? { count += 1; return nil }
}

private let note = UndoDelete.Key(.note, "a")
private let shortcut = UndoDelete.Key(.shortcut, "b")

@MainActor @Test func aDeletedItemHidesAndWaitsForUndo() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    let runs = Runs()
    deletes.delete(note, text: "Deleted “a”", run: runs.run)
    #expect(deletes.hidden == [note])
    #expect(deletes.offer == .init(key: note, text: "Deleted “a”"))

    #expect(deletes.keep(note))
    #expect(deletes.hidden.isEmpty)
    #expect(deletes.offer == nil)
    // Nothing is left to run, or to take back.
    await deletes.finish(.note)
    #expect(runs.count == 0)
    #expect(!deletes.keep(note))
}

@MainActor @Test(.timeLimit(.minutes(1))) func aDeleteRunsWhenUndosTimeIsOver() async {
    let deletes = UndoDelete(undoTime: .milliseconds(10))
    let (ran, done) = AsyncStream<Void>.makeStream()
    deletes.delete(note, text: "") { done.yield(); return nil }
    for await _ in ran { break }
    await deletes.finish(.note)
    #expect(deletes.hidden.isEmpty)
    #expect(deletes.offer == nil)
}

@MainActor @Test func leavingTheForegroundTakesTheDeleteBack() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    let runs = Runs()
    deletes.delete(note, text: "", run: runs.run)
    deletes.keepAll()
    #expect(deletes.hidden.isEmpty)
    #expect(deletes.offer == nil)
    await deletes.finish(.note)
    #expect(runs.count == 0)
}

@MainActor @Test func undoOutOfReachIsCountedEvenWhenNoDeleteWaits() {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    // A delete that still saves its note waits nowhere yet: only the count tells it to stop.
    let before = deletes.outOfReach
    deletes.keepAll()
    #expect(deletes.outOfReach != before)
    // Undo alone leaves the count as it is.
    deletes.delete(note, text: "") { nil }
    deletes.keep(note)
    #expect(deletes.outOfReach == before + 1)
}

@MainActor @Test func aNewerDeleteRunsTheOneThatWaited() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    let first = Runs(), second = Runs()
    deletes.delete(note, text: "first", run: first.run)
    deletes.delete(shortcut, text: "second", run: second.run)
    // Undo is for the newer one; the first is hidden until it is gone.
    #expect(deletes.offer?.key == shortcut)
    #expect(deletes.hidden == [note, shortcut])
    #expect(!deletes.keep(note))

    await deletes.finish(.note)
    #expect(first.count == 1)
    #expect(second.count == 0)
    #expect(deletes.hidden == [shortcut])
}

@MainActor @Test func finishingAKindRunsOnlyItsDeletes() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    let runs = Runs()
    deletes.delete(shortcut, text: "", run: runs.run)
    await deletes.finish(.word)
    #expect(runs.count == 0)
    await deletes.finish(.shortcut)
    #expect(runs.count == 1)
    #expect(deletes.hidden.isEmpty)
}

@MainActor @Test func aFailedDeleteShowsTheItemAgain() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    deletes.delete(note, text: "") { "Couldn't delete" }
    await deletes.finish(.note)
    #expect(deletes.hidden.isEmpty)
    #expect(deletes.failure == "Couldn't delete")
}

@MainActor @Test func aFailureWaitsWhileUndoIsOnOffer() async {
    let deletes = UndoDelete(undoTime: .seconds(3600))
    deletes.delete(note, text: "") { "Couldn't delete" }
    deletes.delete(shortcut, text: "") { nil }
    await deletes.finish(.note)
    // The alert would cover the shortcut's Undo.
    #expect(deletes.failure == nil)

    deletes.keep(shortcut)
    #expect(deletes.failure == "Couldn't delete")
}

@MainActor @Test func onlyTheLayerInFrontShowsTheBanner() {
    let deletes = UndoDelete()
    let sheet = UUID(), sheetOnSheet = UUID()
    #expect(deletes.isFront(nil))

    deletes.opened(sheet)
    deletes.opened(sheetOnSheet)
    #expect(!deletes.isFront(nil))
    #expect(!deletes.isFront(sheet))
    #expect(deletes.isFront(sheetOnSheet))

    deletes.closed(sheetOnSheet)
    #expect(deletes.isFront(sheet))
    deletes.closed(sheet)
    #expect(deletes.isFront(nil))
}

@MainActor @Test(.timeLimit(.minutes(1))) func aDeleteStaysWhenItsTimeEndsOutOfTheForeground() async {
    let deletes = UndoDelete(undoTime: .milliseconds(10), active: { false })
    let runs = Runs()
    deletes.delete(note, text: "", run: runs.run)
    for await offer in deletes.$offer.values where offer == nil { break }
    #expect(deletes.hidden.isEmpty)
    await deletes.finish(.note)
    #expect(runs.count == 0)
}
