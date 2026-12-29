import AppKit
import Observation
import SatzKit

/// The dictations whose text is not out yet, as files (`RecordingStore`): the
/// one on the card, written down while the user talks, and those that could
/// not be transcribed, which the menu and the history offer again.
///
/// A dictation leaves the disk when its text is out, or when the user cancels
/// it (× or Escape). One that could not be transcribed stays, however short:
/// closing its card is not cancelling it, and deleting it is a button of its
/// own.
@MainActor
@Observable
final class Recordings {

    /// Audio of one spot in the text: what is settled and what is still in a
    /// microphone, as one stretch that only grows at its end.
    struct Piece {
        let id: Int
        /// Which file: a new one when the start of the audio was dropped.
        let take: Int
        let transcribed: Int
        let count: Int
        let read: (Range<Int>) -> [Float]

        var file: String { "\(id)-\(take).wav" }
    }

    static let standardFolder = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("satz/recordings", isDirectory: true)

    /// Not transcribed yet, newest first; never the one on the card.
    private(set) var saved: [RecordingStore.Saved] = []
    /// Those that failed or were interrupted. In the rest nothing was heard.
    var waiting: [RecordingStore.Saved] { saved.filter { $0.draft.closed != true } }
    /// The last one nothing was heard in.
    var lastClosed: RecordingStore.Saved? { saved.first { $0.draft.closed == true } }

    @ObservationIgnored private let store: RecordingStore?
    /// The one on the card.
    @ObservationIgnored private(set) var current: UUID?
    /// The one on the card failed once, or came from the list.
    @ObservationIgnored private(set) var isKept = false
    @ObservationIgnored private var base = RecordingStore.Draft(started: .now, app: nil)
    @ObservationIgnored private var written: [String: Int] = [:]
    @ObservationIgnored private var last: RecordingStore.Draft?
    /// The one the card let go of last, for Undo: it goes on in its files.
    @ObservationIgnored private var before: (id: UUID, isKept: Bool, base: RecordingStore.Draft, written: [String: Int])?

    @ObservationIgnored private let trash: (URL) throws -> Void

    /// nil writes nothing, for fixtures.
    init(folder: URL?, saved: [RecordingStore.Saved] = [],
         trash: @escaping (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) {
        store = folder.map(RecordingStore.init)
        self.trash = trash
        self.saved = saved
        refresh()
        clearCancelled()
    }

    /// 0.5.0 and 0.5.1 kept what the user had cancelled as well. Into the
    /// Trash, because the card had said "Recording saved".
    private func clearCancelled() {
        guard let store else { return }
        Task {
            for recording in await store.list() where recording.draft.wasCancelled && recording.id != current { delete(recording) }
        }
    }

    /// Reads the list again: another copy of satz may have added to it, or
    /// the user removed a folder in Finder.
    func refresh() {
        guard let store else { return }
        Task {
            let found = await store.list()
            saved = found.filter { $0.id != current }
        }
    }

    // MARK: - The one on the card

    func begin(app: String?) {
        release()
        current = UUID()
        base = RecordingStore.Draft(started: .now, app: app)
    }

    /// Goes on with one from the list, in its own files.
    func resume(_ loaded: Loaded) {
        release()
        current = loaded.id
        isKept = true
        base = loaded.draft
        last = loaded.draft
        for segment in loaded.draft.segments { written[segment.file] = loaded.audio[segment.id]?.count ?? 0 }
        saved.removeAll { $0.id == loaded.id }
    }

    /// Writes down what is new since the last time.
    func write(_ pieces: [Piece], runs: [RecordingStore.Draft.Run], activeID: Int?, nextID: Int) {
        guard let store, let current, pieces.contains(where: { $0.count > 0 }) || !written.isEmpty else { return }
        for piece in pieces {
            let done = written[piece.file] ?? 0
            // Fewer than before: a microphone that has just handed its audio
            // over, which arrives in the piece a moment later.
            guard piece.count > done else { continue }
            store.append(piece.read(done ..< piece.count), to: piece.file, of: current)
            written[piece.file] = piece.count
        }
        var draft = base
        draft.runs = runs
        draft.segments = pieces.filter { written[$0.file] != nil }.sorted { $0.id < $1.id }
            .map { .init(id: $0.id, file: $0.file, transcribed: $0.transcribed) }
        draft.activeID = activeID
        draft.nextID = nextID
        guard draft != last else { return }
        store.write(draft, of: current)
        last = draft
    }

    /// Everything goes to the disk again at the next `write`: some of it did
    /// not get there (a full disk).
    func rewrite() {
        written = [:]
        last = nil
        guard let store, let current else { return }
        store.remove(current)
    }

    /// Its transcription failed: from now on only its text or the user's
    /// Delete removes it.
    func keep(because failure: String) {
        guard current != nil else { return }
        isKept = true
        base.failure = failure
        base.closed = nil
    }

    /// Nothing was heard in it: it stays, as one that waits for nobody. One
    /// that failed keeps saying why.
    func close(because reason: String) {
        guard current != nil, !isKept else { return }
        base.failure = reason
        base.closed = true
    }

    /// Whether everything said is safe on disk.
    var isSafe: Bool {
        guard let store, let current else { return false }
        return !written.isEmpty && store.isIntact(current)
    }

    /// The card lets go of it; what is on disk stays and joins the list.
    func release() {
        guard let current else { return }
        before = (current, isKept, base, written)
        self.current = nil
        isKept = false
        written = [:]
        last = nil
        refresh()
    }

    /// Undo, right after `release`: the same dictation, in the same files.
    /// False for any other one.
    func takeBack(_ id: UUID) -> Bool {
        guard let before, before.id == id, let store else { return false }
        release()
        self.before = nil
        current = id
        isKept = before.isKept
        base = before.base
        written = before.written
        saved.removeAll { $0.id == id }
        // Moved to the Trash in between, or never whole: written once more.
        if !store.isIntact(id) { rewrite() }
        return true
    }

    /// The text is out, or the user cancelled it.
    func forget() {
        guard let current else { return }
        store?.remove(current)
        release()
        before = nil
    }

    /// satz is quitting.
    func flush() { store?.flush() }

    // MARK: - The list

    struct Loaded {
        let id: UUID
        let draft: RecordingStore.Draft
        let audio: [Int: [Float]]
    }

    func load(_ recording: RecordingStore.Saved) async -> Loaded? {
        guard let loaded = await store?.load(recording.id) else {
            refresh()
            return nil
        }
        return Loaded(id: recording.id, draft: loaded.draft, audio: loaded.audio)
    }

    /// Into the Trash, not deleted: half an hour of talking is one slip of
    /// the hand away from the button beside it.
    func delete(_ recording: RecordingStore.Saved) {
        guard let store else { return }
        do {
            try trash(store.folder(of: recording.id))
            saved.removeAll { $0.id == recording.id }
        } catch {
            Log.note("recording not moved to the Trash: \(error.localizedDescription)")
        }
        refresh()
    }

    /// The whole list, in one go.
    func deleteAll() {
        for recording in saved { delete(recording) }
    }

    func reveal(_ recording: RecordingStore.Saved) {
        guard let store else { return }
        let folder = store.folder(of: recording.id)
        NSWorkspace.shared.activateFileViewerSelecting(recording.draft.segments.map { folder.appendingPathComponent($0.file) })
    }
}
