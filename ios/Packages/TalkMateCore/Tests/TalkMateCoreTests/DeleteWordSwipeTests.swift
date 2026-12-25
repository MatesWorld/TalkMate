import CoreGraphics
import Testing
@testable import TalkMateCore

@Suite("DeleteWordSwipe")
struct DeleteWordSwipeTests {
    @Test func optionDeleteWordBoundariesHandleSpacesPunctuationApostrophesAndEmoji() {
        #expect(DeleteWordSwipe.wordLength(before: "") == nil)
        #expect(DeleteWordSwipe.wordLength(before: "Hello, world. ") == "world. ".count)
        #expect(DeleteWordSwipe.wordLength(before: "Hello, ") == "Hello, ".count)
        #expect(DeleteWordSwipe.wordLength(before: "I don't") == "don't".count)
        #expect(DeleteWordSwipe.wordLength(before: "I don’t ") == "don’t ".count)
        #expect(DeleteWordSwipe.wordLength(before: "hi 😀 ") == "😀 ".count)
        #expect(DeleteWordSwipe.wordLength(before: "   ") == 3)
    }

    @Test func slidingLeftDeletesWordsAndSlidingRightRestoresThemInOrder() {
        var buffer = "one two, don't three! "
        var haptics = 0
        var swipe = DeleteWordSwipe(startX: 300, step: 40)

        // Small jitter (< 1 pitch) does not activate swipe.
        let jitter = swipe.move(
            to: 270,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(!jitter.active && !jitter.changed)
        #expect(buffer == "one two, don't three! ")
        #expect(haptics == 0)

        // Slide 1 step left: removes "three! ".
        let step1 = swipe.move(
            to: 255,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(step1.active && step1.changed)
        #expect(buffer == "one two, don't ")
        #expect(swipe.deletedWordCount == 1)
        #expect(haptics == 1)

        // Slide to 3 steps left: removes "don't " and "two, ".
        let step3 = swipe.move(
            to: 170,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(step3.active && step3.changed)
        #expect(buffer == "one ")
        #expect(swipe.deletedWordCount == 3)
        #expect(haptics == 3)

        // Slide right back to 1 step: restores "two, " then "don't ".
        let backTo1 = swipe.move(
            to: 250,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(backTo1.active && backTo1.changed)
        #expect(buffer == "one two, don't ")
        #expect(swipe.deletedWordCount == 1)
        #expect(haptics == 5)

        // Lifting keeps what stayed deleted and clears the undo stack.
        let keptDeleted = swipe.finish()
        #expect(keptDeleted == 1)
        #expect(swipe.deletedWordCount == 0)
        #expect(!swipe.isActive)
    }

    @Test func stopsCleanlyWhenContextEmpties() {
        var buffer = "solo"
        var haptics = 0
        var swipe = DeleteWordSwipe(startX: 300, step: 30)

        // Slide far enough for 5 words when only 1 exists.
        let result = swipe.move(
            to: 100,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(result.active && result.changed)
        #expect(buffer.isEmpty)
        #expect(swipe.deletedWordCount == 1)
        #expect(haptics == 1)

        // Sliding back right restores "solo".
        let restore = swipe.move(
            to: 300,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) },
            onStep: { haptics += 1 }
        )
        #expect(restore.active && restore.changed)
        #expect(buffer == "solo")
        #expect(swipe.deletedWordCount == 0)
        #expect(haptics == 2)
    }

    @Test func slidingBackToZeroRestoresInitialDeletedCharacter() {
        // Touch-down deleted "!" from "hello world!", leaving "hello world".
        var buffer = "hello world"
        var swipe = DeleteWordSwipe(startX: 300, step: 40, initialDeleted: "!")

        _ = swipe.move(
            to: 250,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) }
        )
        #expect(buffer == "hello ")

        _ = swipe.move(
            to: 300,
            readBefore: { buffer },
            deleteBackward: { buffer.removeLast($0) },
            insertText: { buffer.append($0) }
        )
        #expect(buffer == "hello world!")
    }
}
