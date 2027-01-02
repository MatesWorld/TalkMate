import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `history.*` and `recordings.*`: Home's Recents with dictation stats, Re-transcribe, Save to
/// Notes, and playing a dictation's recording.
@MainActor
final class HistoryHandler {
    /// The streak calendar's five weeks.
    private static let activityDays = 35

    private let app: BridgeApp
    private let playback = HistoryPlayback()
    private var following: [AnyCancellable] = []
    /// Events start once the screens have asked for History.
    private var asked = false

    init(_ app: BridgeApp, _ handlers: BridgeHandlers) {
        self.app = app
        let coordinator = app.coordinator
        playback.changed = { playing, failed in
            app.emit(.recordingsPlayback, Wire.Playback(playing: playing?.uuidString, failed: failed))
        }
        coordinator.$historyRevision.dropFirst().sink { [weak self] _ in Task { @MainActor [weak self] in self?.changed() } }.store(in: &following)
        // A dictation that waits to be deleted leaves the list and the stats.
        app.deletes.$hidden.map { $0.filter { $0.kind == .dictation || $0.kind == .clipboard } }.removeDuplicates().dropFirst()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.changed() } }.store(in: &following)
        coordinator.$retranscribing.removeDuplicates().dropFirst().sink { [weak self] id in
            Task { @MainActor [weak self] in
                guard let self, self.asked else { return }
                self.app.emit(.historyRetranscribing, Wire.Retranscribing(id: id?.uuidString))
            }
        }.store(in: &following)
        let center = NotificationCenter.default
        // The keyboard may have dictated while TalkMate was away.
        center.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.changed() } }.store(in: &following)
        // The keyboard can use the recording again as soon as playback ends.
        center.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.playback.stop() } }.store(in: &following)

        handlers.answer(.historyList) { [weak self] in
            self?.asked = true
            let hidden = app.deletes.hidden
            let entries = await coordinator.recents().filter { !hidden.contains($0.id) }
            let stats = DictationStats(entries: entries.compactMap(\.dictation).map { (date: $0.createdAt, text: $0.finalText) }, now: Date(), activityDays: Self.activityDays)
            return Wire.History(entries: entries.map(Self.wire), recorded: coordinator.recordingIDs().map(\.uuidString).sorted(),
                                stats: Self.wire(stats), retranscribing: coordinator.retranscribing?.uuidString)
        }
        handlers.answer(.historyRetranscribe) { [playback] (request: Wire.ID) in
            let entry = try await Self.entry(request.id, coordinator)
            playback.stop()
            return Wire.Failure(failure: await coordinator.retranscribe(entry))
        }
        handlers.answer(.historySaveToNotes) { (request: Wire.Text) in
            guard !request.text.isEmpty, request.text.utf8.count <= 1_000_000 else { throw BridgeError.badParams }
            return Wire.SavedNote(noteId: coordinator.saveNote(html: NoteText.html(fromPlainText: request.text))?.id)
        }
        handlers.run(.recordingsToggle) { [playback] (request: Wire.ID) in
            guard let id = UUID(uuidString: request.id) else { throw BridgeError.badParams }
            playback.toggle(id)
        }
        handlers.run(.recordingsStop) { [playback] in playback.stop() }
    }

    /// Deletes a dictation with Undo, for `deletes.delete`.
    func delete(_ id: String, text: String) async throws {
        let entry = try await Self.entry(id, app.coordinator)
        if playback.playing == entry.id { playback.stop() }
        app.deletes.delete(.init(.dictation, entry.id.uuidString), text: text) { [weak self, coordinator = app.coordinator] in
            guard await coordinator.deleteHistory(entry.id) else { return "Couldn't delete the dictation. Try again." }
            // A list read before the delete may still hold the row.
            self?.changed()
            return nil
        }
    }

    private func changed() {
        guard asked else { return }
        app.emit(.historyChanged, Wire.Revision(revision: app.coordinator.historyRevision))
    }

    private static func entry(_ id: String, _ coordinator: DictationCoordinator) async throws -> HistoryEntry {
        guard let id = UUID(uuidString: id) else { throw BridgeError.badParams }
        guard let entry = await coordinator.historyEntry(id) else { throw BridgeError.notFound }
        return entry
    }

    private static func wire(_ entry: RecentEntry) -> Wire.HistoryEntry {
        let spoken = entry.dictation
        return Wire.HistoryEntry(kind: spoken == nil ? .clipboard : .dictation, id: entry.id.id, createdAt: entry.createdAt,
                                 rawText: spoken?.rawText ?? "", finalText: entry.text, outcome: spoken?.outcome.rawValue,
                                 hasTranscript: spoken?.hasTranscript ?? false, hasAIEdit: spoken?.hasAIEdit ?? false)
    }

    private static func wire(_ stats: DictationStats) -> Wire.DictationStats {
        func day(_ day: DictationStats.Day) -> Wire.Day { Wire.Day(date: day.date, words: day.words, dictations: day.dictations) }
        return Wire.DictationStats(today: day(stats.today), week: stats.week.map(day), weekWords: stats.weekWords,
                                   weekDictations: stats.weekDictations, activity: stats.activity.map(day),
                                   currentStreak: stats.currentStreak, bestStreak: stats.bestStreak)
    }
}
