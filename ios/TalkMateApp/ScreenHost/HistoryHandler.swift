import AVFAudio
import Combine
import Foundation
import TalkMateCore
import TalkMateScreenContract
import UIKit

/// `history.*` and `recordings.*`: Home's dictations with their stats, Re-transcribe, Save to
/// Notes, and playing a dictation's recording.
@MainActor
final class HistoryHandler {
    /// The streak calendar's five weeks.
    private static let activityDays = 35

    private let app: BridgeApp
    private let playback = RecordingPlayback()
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
        app.deletes.$hidden.map { $0.filter { $0.kind == .dictation } }.removeDuplicates().dropFirst()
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
            let entries = await coordinator.history().filter { !hidden.contains(.init(.dictation, $0.id.uuidString)) }
            let stats = DictationStats(entries: entries.map { (date: $0.createdAt, text: $0.finalText) }, now: Date(), activityDays: Self.activityDays)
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
        guard let entry = await coordinator.history().first(where: { $0.id == id }) else { throw BridgeError.notFound }
        return entry
    }

    private static func wire(_ entry: HistoryEntry) -> Wire.HistoryEntry {
        Wire.HistoryEntry(id: entry.id.uuidString, createdAt: entry.createdAt, rawText: entry.rawText, finalText: entry.finalText,
                          outcome: entry.outcome.rawValue, hasTranscript: entry.hasTranscript, hasAIEdit: entry.hasAIEdit)
    }

    private static func wire(_ stats: DictationStats) -> Wire.DictationStats {
        func day(_ day: DictationStats.Day) -> Wire.Day { Wire.Day(date: day.date, words: day.words, dictations: day.dictations) }
        return Wire.DictationStats(today: day(stats.today), week: stats.week.map(day), weekWords: stats.weekWords,
                                   weekDictations: stats.weekDictations, activity: stats.activity.map(day),
                                   currentStreak: stats.currentStreak, bestStreak: stats.bestStreak)
    }
}

/// Plays one local recording at a time, as Home's `HistoryPlayback` does for the Swift screen.
/// The keyboard can use the recording again as soon as playback ends.
@MainActor
private final class RecordingPlayback: NSObject, AVAudioPlayerDelegate {
    private(set) var playing: UUID?
    /// Tells what plays now, and whether a recording just could not be played.
    var changed: (UUID?, Bool) -> Void = { _, _ in }
    private var player: AVAudioPlayer?
    private var access: DictationRecordings.Access?

    func toggle(_ id: UUID) {
        let wasPlaying = playing == id
        stop()
        guard !wasPlaying else { return }
        guard let recordings = DictationRecordings.shared, let access = recordings.acquire(id),
              let player = try? AVAudioPlayer(contentsOf: recordings.recording(id)) else { changed(nil, true); return }
        player.delegate = self
        guard player.play() else { changed(nil, true); return }
        self.access = access
        self.player = player
        playing = id
        changed(id, false)
    }

    func stop() {
        guard player != nil || playing != nil else { return }
        end(failed: false)
    }

    private func end(failed: Bool) {
        player?.stop()
        player = nil
        access = nil
        playing = nil
        changed(nil, failed)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finished = ObjectIdentifier(player)
        Task { @MainActor in
            guard let current = self.player, ObjectIdentifier(current) == finished else { return }
            self.end(failed: !flag)
        }
    }
}
