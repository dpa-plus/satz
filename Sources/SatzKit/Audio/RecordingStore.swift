import Foundation

/// Recordings on disk, from the first seconds of talking until their text is
/// out. What was said used to live in memory only: a provider that refused
/// half an hour of it, a second dictation thrown away after that, a crash or
/// a restart, and it was gone.
///
/// One folder per dictation, readable only by the user like the history: the
/// audio as ordinary WAV files, which any player opens, and the text so far
/// with its placeholders beside them. All work happens in order on one queue,
/// away from the interface and the microphone.
public final class RecordingStore: @unchecked Sendable {

    /// The card's text and which audio belongs where in it.
    public struct Draft: Codable, Equatable, Sendable {
        /// A stretch of text: written from a recording, that recording's
        /// placeholder, or (neither) the user's own.
        public struct Run: Codable, Equatable, Sendable {
            public var text: String
            public var segment: Int?
            public var marker: Int?

            public init(text: String, segment: Int? = nil, marker: Int? = nil) {
                self.text = text
                self.segment = segment
                self.marker = marker
            }
        }

        public struct Segment: Codable, Equatable, Sendable {
            public var id: Int
            public var file: String
            /// Samples the text shown was made from.
            public var transcribed: Int

            public init(id: Int, file: String, transcribed: Int) {
                self.id = id
                self.file = file
                self.transcribed = transcribed
            }
        }

        public var started: Date
        /// The application it was dictated into, when known.
        public var app: String?
        public var runs: [Run] = []
        public var segments: [Segment] = []
        public var activeID: Int?
        public var nextID = 1
        /// Why there is no text yet, in the words the card used.
        public var failure: String?
        /// Nothing was heard in it: kept like the others, but nothing that
        /// waits for the user.
        public var closed: Bool?

        public init(started: Date, app: String?) {
            self.started = started
            self.app = app
        }

        public var text: String { runs.filter { $0.marker == nil }.map(\.text).joined() }

        /// Cancelled by the user, in 0.5.0 or 0.5.1: later versions keep none
        /// of those. One that had failed kept its own reason.
        public var wasCancelled: Bool { closed == true && (failure == "Verworfen" || failure == "Discarded") }
    }

    public struct Saved: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let draft: Draft
        public let seconds: Double

        public init(id: UUID, draft: Draft, seconds: Double) {
            self.id = id
            self.draft = draft
            self.seconds = seconds
        }
    }

    public let folder: URL
    private static let rate = 16_000
    private static let header = 44
    private static let draftName = "dictation.json"
    private let queue = DispatchQueue(label: "plus.dpa.satz.recordings", qos: .utility)
    /// Only touched on `queue`: dictations with a write that failed.
    private var damaged: Set<UUID> = []

    public init(folder: URL) {
        self.folder = folder
    }

    public func folder(of id: UUID) -> URL {
        folder.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    // MARK: - Writing

    /// Adds samples to the end of one of a dictation's files.
    public func append(_ samples: [Float], to file: String, of id: UUID) {
        guard !samples.isEmpty else { return }
        write(id) { folder in
            let url = folder.appendingPathComponent(file)
            if !FileManager.default.fileExists(atPath: url.path) {
                // Private from its first byte.
                guard FileManager.default.createFile(atPath: url.path, contents: WAVEncoder.encode(samples: [], sampleRate: Self.rate),
                                                     attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) }
            }
            let handle = try FileHandle(forUpdating: url)
            defer { try? handle.close() }
            // After the last whole sample: behind one cut off in the middle,
            // everything that follows would be noise.
            let data = Int(try handle.seekToEnd()) - Self.header
            try handle.seek(toOffset: UInt64(Self.header + max(0, data) / 2 * 2))
            try handle.write(contentsOf: WAVEncoder.pcm16(samples[...]))
            // The sizes in the header last: cut off before that, the file is
            // still read to its end (`read`).
            let bytes = UInt32(clamping: Int(try handle.offset()) - Self.header)
            try handle.seek(toOffset: 4)
            try handle.write(contentsOf: Self.bytes(36 + bytes))
            try handle.seek(toOffset: 40)
            try handle.write(contentsOf: Self.bytes(bytes))
            try handle.synchronize()
        }
    }

    /// Replaces the dictation's text and bookkeeping in one step, and removes
    /// audio files it no longer names.
    public func write(_ draft: Draft, of id: UUID) {
        write(id) { folder in
            let temporary = folder.appendingPathComponent(".\(Self.draftName).new")
            try? FileManager.default.removeItem(at: temporary)
            guard FileManager.default.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(draft),
                                                 attributes: [.posixPermissions: 0o600]),
                  rename(temporary.path, folder.appendingPathComponent(Self.draftName).path) == 0
            else { throw CocoaError(.fileWriteUnknown) }
            let named = Set(draft.segments.map(\.file))
            for file in Self.audioFiles(in: folder) where !named.contains(file) {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent(file))
            }
        }
    }

    private func write(_ id: UUID, _ work: @escaping @Sendable (URL) throws -> Void) {
        queue.async { [self] in
            do {
                let folder = folder(of: id)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try work(folder)
            } catch {
                damaged.insert(id)
            }
        }
    }

    /// The text is out, or the user cancelled it.
    public func remove(_ id: UUID) {
        queue.async { [self] in
            damaged.remove(id)
            try? FileManager.default.removeItem(at: folder(of: id))
        }
    }

    /// Once everything asked for so far is on disk: whether all of it is.
    /// Forgets an earlier failure, so writing it anew can be judged anew.
    public func isIntact(_ id: UUID) -> Bool {
        queue.sync {
            guard damaged.remove(id) == nil, let draft = Self.draft(in: folder(of: id)) else { return false }
            return draft.segments.allSatisfy { FileManager.default.fileExists(atPath: folder(of: id).appendingPathComponent($0.file).path) }
        }
    }

    /// Waits until everything asked for so far is on disk.
    public func flush() {
        queue.sync {}
    }

    // MARK: - Reading

    /// Every dictation with audio in it, newest first.
    public func list() async -> [Saved] {
        await withCheckedContinuation { continuation in
            queue.async { [self] in continuation.resume(returning: saved()) }
        }
    }

    private func saved() -> [Saved] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.compactMap { name -> Saved? in
            guard let id = UUID(uuidString: name) else { return nil }
            let folder = folder(of: id)
            guard let draft = Self.draft(in: folder) else { return nil }
            let samples = draft.segments.reduce(0) { $0 + Self.samples(in: folder.appendingPathComponent($1.file)) }
            guard samples > 0 else { return nil }
            return Saved(id: id, draft: draft, seconds: Double(samples) / Double(Self.rate))
        }
        .sorted { $0.draft.started > $1.draft.started }
    }

    /// The draft of a saved dictation and the audio of its segments.
    public func load(_ id: UUID) async -> (draft: Draft, audio: [Int: [Float]])? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                let folder = folder(of: id)
                guard let draft = Self.draft(in: folder) else { return continuation.resume(returning: nil) }
                var audio: [Int: [Float]] = [:]
                for segment in draft.segments { audio[segment.id] = Self.read(folder.appendingPathComponent(segment.file)) }
                continuation.resume(returning: (draft, audio))
            }
        }
    }

    /// The draft; one made up from the audio alone where the file is missing
    /// or damaged, because the audio is what cannot be said again.
    private static func draft(in folder: URL) -> Draft? {
        let url = folder.appendingPathComponent(draftName)
        if let data = try? Data(contentsOf: url), let draft = try? JSONDecoder().decode(Draft.self, from: data) { return draft }
        let files = audioFiles(in: folder)
        guard !files.isEmpty else { return nil }
        let created = (try? FileManager.default.attributesOfItem(atPath: folder.path))?[.creationDate] as? Date
        var draft = Draft(started: created ?? .now, app: nil)
        for (index, file) in files.enumerated() {
            draft.segments.append(.init(id: index + 1, file: file, transcribed: 0))
        }
        draft.nextID = files.count + 1
        return draft
    }

    private static func audioFiles(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [])
            .filter { $0.hasSuffix(".wav") }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private static func samples(in file: URL) -> Int {
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int ?? 0
        return max(0, size - header) / 2
    }

    /// To the end of the file, whatever its header says: cut off in the
    /// middle of a write, the header is the part that is behind.
    private static func read(_ file: URL) -> [Float] {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count > header else { return [] }
        return data.withUnsafeBytes { bytes in
            (0 ..< (bytes.count - header) / 2).map {
                Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: header + $0 * 2, as: Int16.self))) / 32_767
            }
        }
    }

    private static func bytes(_ value: UInt32) -> Data {
        withUnsafeBytes(of: value.littleEndian) { Data($0) }
    }
}
