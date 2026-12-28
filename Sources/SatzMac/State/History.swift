import Foundation
import Observation
import SatzKit

/// The last transcripts, so a paste that went somewhere unexpected is not a
/// lost paragraph, and something said yesterday can be found again.
///
/// Kept across restarts in a file only the user can read (0600, like the API
/// keys), because a history that empties on every update looked broken. As
/// many as the user chose (none at all is a choice), and "Leeren" deletes
/// them from disk too.
@MainActor
@Observable
final class History {

    struct Entry: Identifiable, Equatable, Codable {
        var id = UUID()
        let text: String
        let date: Date
        /// The application it was dictated into, when known.
        let app: String?
        /// False when it only reached the clipboard, or nobody took it from there.
        let pasted: Bool
        /// The text before cleanup, when what was pasted differs from it.
        var original: String? = nil
        /// nil when cleanup was off; "ok", or why it did not work ("Zu langsam").
        var cleanup: String? = nil
        /// Set when nobody took the text from the clipboard. 0.5.0 also set it
        /// for every app that shows no text field, where the text had gone in.
        var pasteUnconfirmed: Bool? = nil
    }

    /// The menu shows this many: the newest in full, the rest as lines.
    static let shownInMenu = 4
    static let standardLimit = 50
    /// "All": no limit anyone would reach.
    static let keepAll = 100_000
    /// The choices in Settings, 0 being "keep none".
    static let limits = [0, 10, 50, 200, keepAll]

    /// Where the history is kept. nil keeps it in memory only (fixtures).
    static let standardFile = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("satz/history.json")

    private(set) var entries: [Entry] = []
    enum StorageFailure: Equatable {
        case reading
        case saving
        case deleting
    }
    /// The displayed entries remain usable even when their disk update fails.
    private(set) var storageFailure: StorageFailure?

    /// A recovered file is a warning in History, not a failed save on every paste.
    private(set) var incomplete = false
    var canClear: Bool { !entries.isEmpty || incomplete || storageFailure != nil }

    var storageWarningTitle: String? {
        switch storageFailure {
        case .reading: de("Verlauf nicht lesbar", en: "Cannot read history")
        case .saving: de("Verlauf nicht gespeichert", en: "History not saved")
        case .deleting: de("Verlauf nicht gelöscht", en: "History not cleared")
        case nil: incomplete ? de("Verlauf unvollständig", en: "History incomplete") : nil
        }
    }

    var storageWarningDetail: String? {
        switch storageFailure {
        case .reading:
            de("satz lässt die gespeicherten Diktate unverändert und versucht beim nächsten Speichern erneut, sie zu lesen.",
               en: "Saved dictations are untouched. satz will try reading them again on the next save.")
        case .saving:
            de("Neue Texte und Änderungen bleiben nur bis zum Beenden in satz. Kopiere wichtige Texte vorher.",
               en: "New text and changes are kept in satz only until you quit. Copy important text first.")
        case .deleting:
            de("Gespeicherte Texte konnten hier nicht gelöscht werden. Sie können beim nächsten Start wieder erscheinen.",
               en: "Saved text could not be deleted here. It may appear again when satz next starts.")
        case nil:
            incomplete
                ? de("Einige Diktate waren nicht lesbar. Das Original bleibt auf diesem Mac. „Leeren“ löscht auch die Sicherung.",
                     en: "Some dictations could not be read. The original stays on this Mac. Clear also deletes the recovery copy.")
                : nil
        }
    }
    @ObservationIgnored private let file: URL?
    @ObservationIgnored private var needsRead = false
    @ObservationIgnored private var damagedOriginal: Data?
    @ObservationIgnored private var forgotten: Set<UUID> = []

    /// How many are kept. Lowering it drops the oldest at once, from disk too.
    var limit: Int {
        didSet { save() }
    }

    init(entries: [Entry] = [], file: URL? = nil, limit: Int = keepAll) {
        self.file = file
        self.limit = limit
        self.entries = entries
        if limit <= 0 { clear(); return }
        guard let file, entries.isEmpty else { return }
        do {
            try load(file)
        } catch {
            // A read error can be transient. Never rename an empty list over
            // an existing file just because the next write is allowed.
            needsRead = true
            storageFailure = .reading
        }
    }

    /// The wrapper consumes one whole JSON element even when that entry is
    /// invalid. Decoding [Entry] directly loses the whole list on one bad date.
    private struct Row: Decodable {
        let entry: Entry?
        init(from decoder: Decoder) { entry = try? Entry(from: decoder) }
    }

    private static func recoveryCopies(for file: URL) throws -> [URL] {
        let prefix = file.lastPathComponent + ".recovery-"
        do {
            return try FileManager.default.contentsOfDirectory(
                at: file.deletingLastPathComponent(), includingPropertiesForKeys: nil
            ).filter {
                let name = $0.lastPathComponent
                return name.hasPrefix(prefix) && UUID(uuidString: String(name.dropFirst(prefix.count))) != nil
            }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    private func load(_ file: URL) throws {
        incomplete = try !Self.recoveryCopies(for: file).isEmpty
        let data: Data
        do {
            data = try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return
        }
        let rows = try? JSONDecoder().decode([Row].self, from: data)
        let valid = rows?.compactMap(\.entry) ?? []
        if rows?.count != valid.count {
            // No write on launch. Require a private, byte-for-byte recovery
            // copy before the first edit replaces even a wholly malformed file.
            damagedOriginal = data
            incomplete = true
        }
        // On a successful retry, newer in-memory dictations stay at the top.
        entries.append(contentsOf: valid)
        trim()
    }

    func add(_ text: String, app: String?, pasted: Bool, at date: Date = .now, original: String? = nil,
             cleanup: String? = nil, pasteUnconfirmed: Bool = false) {
        // Off means nothing is written, not written and then forgotten.
        guard !text.isEmpty, limit > 0 else { return }
        entries.insert(Entry(text: text, date: date, app: app, pasted: pasted,
                             original: original == text ? nil : original, cleanup: cleanup,
                             pasteUnconfirmed: pasteUnconfirmed ? true : nil), at: 0)
        save()
    }

    /// How long the dictations are, newest first: what was said, before any
    /// cleanup. For the cleanup's estimate.
    var spokenLengths: [Int] {
        // As Unicode scalars, the way Windows and Linux count (`CleanupTiming.characters`).
        entries.map { CleanupTiming.characters($0.original ?? $0.text) }
    }

    func remove(_ entry: Entry) {
        entries.removeAll { $0.id == entry.id }
        if incomplete { forgotten.insert(entry.id) }
        save()
    }

    func clear() {
        entries.removeAll()
        damagedOriginal = nil
        needsRead = false
        forgotten.removeAll()
        guard let file else { storageFailure = nil; return }
        do {
            try deleteFiles(file)
            storageFailure = nil
        } catch {
            storageFailure = .deleting
        }
    }

    private func deleteFiles(_ file: URL) throws {
        // Discover copies even on a launch with History off. unlink never
        // descends into a directory found in place of a regular file.
        var failed = false
        for url in try Self.recoveryCopies(for: file) + [file] {
            if unlink(url.path) != 0 && errno != ENOENT { failed = true }
        }
        guard !failed else { throw CocoaError(.fileWriteUnknown) }
        incomplete = false
    }

    private func trim() {
        guard entries.count > limit else { return }
        if incomplete { forgotten.formUnion(entries.dropFirst(limit).map(\.id)) }
        entries.removeLast(entries.count - limit)
    }

    /// Removing a row or trimming the history must forget it in recovery
    /// copies too. Preserve malformed rows that never appeared in the list.
    private func forgetRemovedRows(_ file: URL) throws {
        guard !forgotten.isEmpty else { return }
        let backups = try Self.recoveryCopies(for: file)
        incomplete = !backups.isEmpty
        for backup in backups {
            let data = try Data(contentsOf: backup)
            guard let rows = try? JSONSerialization.jsonObject(with: data) as? [Any] else { continue }
            let kept = rows.filter { row in
                guard let value = (row as? [String: Any])?["id"] as? String,
                      let id = UUID(uuidString: value) else { return true }
                return !forgotten.contains(id)
            }
            if kept.count != rows.count {
                try Self.write(JSONSerialization.data(withJSONObject: kept), to: backup)
            }
        }
        forgotten.removeAll()
    }

    private func save() {
        guard limit > 0 else { return clear() }
        trim()
        guard let file else { storageFailure = nil; return }
        do {
            if storageFailure == .deleting {
                try deleteFiles(file)
                storageFailure = nil
            }
            if needsRead {
                try load(file)
                needsRead = false
            }
            if let original = damagedOriginal {
                let backup = file.appendingPathExtension("recovery-\(UUID().uuidString)")
                try Self.write(original, to: backup)
                damagedOriginal = nil
            }
            try forgetRemovedRows(file)
            try Self.write(JSONEncoder().encode(entries), to: file)
            storageFailure = nil
        } catch {
            // A failed history update must never turn a completed paste into
            // Retry. Keep the entries usable and report disk state separately.
            if storageFailure != .deleting { storageFailure = .saving }
        }
    }

    private static func write(_ data: Data, to file: URL) throws {
        let manager = FileManager.default
        // Written beside it at 0600, so the text is never on disk with looser
        // permissions, then moved over the old file in one step.
        let temporary = file.deletingLastPathComponent().appendingPathComponent(".\(file.lastPathComponent).\(UUID().uuidString).new")
        defer { try? manager.removeItem(at: temporary) }
        try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        guard manager.createFile(atPath: temporary.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        guard rename(temporary.path, file.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
