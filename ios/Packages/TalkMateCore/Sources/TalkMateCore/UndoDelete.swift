import Combine
import Foundation

/// Delete with Undo, as on the desktop (`src/lib/undoDelete.ts`). A deleted item leaves the screen
/// at once and a banner offers Undo. Nothing is really deleted until Undo's time is over: no item
/// can be put back as it was (its recording, its history, its id) and sync sends a delete within
/// seconds, so Undo only shows the item again.
///
/// TalkMate has one of these, which every screen shares:
///
///     notes.filter { !deletes.hidden.contains(.init(.note, $0.id)) }
///     deletes.delete(.init(.note, note.id), text: "Deleted “Shopping list”") { … return nil }
@MainActor
public final class UndoDelete: ObservableObject {
    /// How long Undo stays.
    public nonisolated static let undoTime = Duration.seconds(6)

    public enum Kind: Sendable { case dictation, clipboard, note, shortcut, word, model }

    /// An item that can wait to be deleted: its kind and its id.
    public struct Key: Hashable, Sendable {
        public let kind: Kind
        public let id: String

        public init(_ kind: Kind, _ id: String) {
            self.kind = kind
            self.id = id
        }
    }

    /// The delete whose Undo the banner offers.
    public struct Offer: Equatable, Sendable {
        public let key: Key
        /// What the banner says, such as "Deleted “Shopping list”".
        public let text: String
    }

    /// Deletes an item for real. It returns an error's text when it fails.
    public typealias Run = @MainActor () async -> String?

    /// The items that wait to be deleted, or are being deleted right now. A screen leaves these out
    /// of what it shows.
    @Published public private(set) var hidden: Set<Key> = []
    @Published public private(set) var offer: Offer?
    /// Why a delete failed, until the user has read it. Its item shows again. Nil while Undo is on
    /// offer: the alert that says it would cover the banner, so it waits until the offer is over.
    public var failure: String? {
        get { offer == nil ? failed : nil }
        set { failed = newValue }
    }
    @Published private var failed: String?
    /// The sheets on screen that can show the banner, in the order they opened.
    @Published private var sheets: [UUID] = []

    /// The offered delete, and the time that runs it.
    private var run: Run?
    private var timer: Task<Void, Never>?
    /// The deletes that run right now: too late for Undo, and not gone yet.
    private var going: [Key: Task<Void, Never>] = [:]
    private let time: Duration
    /// Whether TalkMate is in the foreground, where Undo is in the user's reach. A delete that
    /// does something first asks this too: `keepAll` may come a moment after TalkMate has left.
    public let active: @MainActor () -> Bool

    /// `active` says whether TalkMate is in the foreground right now. The app gives it, so this
    /// helper needs nothing from iOS.
    public init(undoTime: Duration = UndoDelete.undoTime, active: @escaping @MainActor () -> Bool = { true }) {
        time = undoTime
        self.active = active
    }

    /// Hides the item with `key` and offers Undo under `text`. When Undo's time is over, `run`
    /// deletes the item for real and takes it out of its lists. If `run` fails, the item shows again.
    public func delete(_ key: Key, text: String, run: @escaping Run) {
        guard !hidden.contains(key) else { return }
        // The banner shows one delete at a time, so Undo is offered for the latest one only: the
        // delete that waited runs at once.
        start()
        hidden.insert(key)
        offer = Offer(key: key, text: text)
        self.run = run
        // The time is counted here and not by a screen, so leaving the screen never loses the delete.
        timer = Task { [weak self, time] in
            try? await Task.sleep(for: time)
            if !Task.isCancelled { self?.timeIsOver() }
        }
    }

    /// Takes back the delete that waits under `key`, as Undo does. Also for when the user does
    /// something else with the item first, such as choosing a model that waits to be deleted.
    /// False when no delete waits there: the item is being deleted already, or never was.
    @discardableResult
    public func keep(_ key: Key) -> Bool {
        guard offer?.key == key else { return false }
        timer?.cancel()
        (timer, run, offer) = (nil, nil, nil)
        hidden.remove(key)
        return true
    }

    /// Takes back every delete that waits. For when Undo goes out of reach, so nothing is deleted
    /// behind it: TalkMate leaves the foreground, or an alert covers the screen.
    public func keepAll() {
        outOfReach += 1
        if let key = offer?.key { keep(key) }
    }

    /// How many times Undo went out of reach. A delete that does something first, such as saving
    /// a note, reads this before and after, and stops when it changed: its Delete was tapped before
    /// Undo went out of reach.
    public private(set) var outOfReach = 0

    /// Runs the deletes of one kind that wait, and returns when they are done. For before an item
    /// of that kind is added or renamed: a new item with the name of one that waits would clash.
    public func finish(_ kind: Kind) async {
        if offer?.key.kind == kind { start() }
        for task in going.filter({ $0.key.kind == kind }).values { await task.value }
    }

    /// Whether `sheet` is the layer in front, the only one that shows the banner. Nil is the screen
    /// under every sheet. A sheet on an iPad does not cover what is under it, so each layer asks.
    public func isFront(_ sheet: UUID?) -> Bool { sheets.last == sheet }

    /// A sheet that can show the banner opened, in front of the others.
    public func opened(_ sheet: UUID) {
        if !sheets.contains(sheet) { sheets.append(sheet) }
    }

    public func closed(_ sheet: UUID) {
        sheets.removeAll { $0 == sheet }
    }

    /// Undo's time is over, so the offered delete runs. Not while TalkMate is out of the foreground:
    /// Undo was out of reach, so the item stays. This asks `active` and does not wait for
    /// `keepAll`, which the app may call a moment after it has left.
    private func timeIsOver() {
        if active() { start() } else { keepAll() }
    }

    /// Runs the offered delete now. Its Undo is over.
    private func start() {
        guard let key = offer?.key, let run else { return }
        timer?.cancel()
        (timer, self.run, offer) = (nil, nil, nil)
        // The item stays hidden until it is gone, so it never shows in between.
        going[key] = Task {
            let error = await run()
            going[key] = nil
            hidden.remove(key)
            // Only the latest failure is kept.
            if let error { failed = error }
        }
    }
}
