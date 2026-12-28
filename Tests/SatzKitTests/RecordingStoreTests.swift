import Foundation
import Testing
@testable import SatzKit

private func scratch() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("satz-recordings-\(UUID().uuidString)", isDirectory: true)
}

private func tone(_ count: Int, from: Int = 0) -> [Float] { (from ..< from + count).map { Float($0 % 200 - 100) / 400 } }

private func draft(_ files: [String], text: String = "") -> RecordingStore.Draft {
    var draft = RecordingStore.Draft(started: Date(timeIntervalSince1970: 1_798_000_000), app: "Mail")
    draft.runs = [.init(text: text, segment: 1), .init(text: " …", marker: 1)]
    draft.segments = files.enumerated().map { .init(id: $0 + 1, file: $1, transcribed: 0) }
    draft.nextID = files.count + 1
    return draft
}

private func permissions(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
}

@Test func whatIsAppendedIsAnOrdinaryPrivateWAVAndComesBack() async throws {
    let store = RecordingStore(folder: scratch()), id = UUID()
    defer { try? FileManager.default.removeItem(at: store.folder) }
    store.append(tone(16_000), to: "1-0.wav", of: id)
    store.append(tone(8_000, from: 16_000), to: "1-0.wav", of: id)
    store.write(draft(["1-0.wav"], text: "Hallo"), of: id)
    #expect(store.isIntact(id))

    let file = store.folder(of: id).appendingPathComponent("1-0.wav")
    let wav = try #require(WAVDecoder.decode(try Data(contentsOf: file)))
    #expect(wav.sampleRate == 16_000 && wav.samples.count == 24_000)
    #expect(permissions(file) == 0o600 && permissions(store.folder(of: id)) == 0o700)
    #expect(permissions(store.folder(of: id).appendingPathComponent("dictation.json")) == 0o600)

    let saved = try #require(await store.list().first)
    #expect(saved.id == id && saved.seconds == 1.5 && saved.draft.text == "Hallo" && saved.draft.app == "Mail")
    let loaded = try #require(await store.load(id))
    #expect(loaded.audio[1]?.count == 24_000)
    #expect(zip(loaded.audio[1] ?? [], tone(24_000)).allSatisfy { abs($0 - $1) < 0.0001 })

    store.remove(id)
    #expect(await store.list().isEmpty)
    #expect(!FileManager.default.fileExists(atPath: store.folder(of: id).path))
}

@Test func aFileCutOffBeforeItsHeaderWasBroughtUpToDateIsReadToItsEnd() async throws {
    let store = RecordingStore(folder: scratch()), id = UUID()
    defer { try? FileManager.default.removeItem(at: store.folder) }
    store.append(tone(16_000), to: "1-0.wav", of: id)
    store.write(draft(["1-0.wav"]), of: id)
    store.flush()
    let handle = try FileHandle(forWritingTo: store.folder(of: id).appendingPathComponent("1-0.wav"))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(count: 16_001))
    try handle.close()
    #expect(await store.load(id)?.audio[1]?.count == 24_000)
    #expect(await store.list().first?.seconds == 1.5)
    // Going on from there: the odd byte at the end must not shift what follows.
    store.append(tone(8_000), to: "1-0.wav", of: id)
    let audio = try #require(await store.load(id)?.audio[1])
    #expect(audio.count == 32_000)
    #expect(zip(audio[24_000...], tone(8_000)).allSatisfy { abs($0 - $1) < 0.0001 })
}

@Test(arguments: [nil, "{\"started\":"]) func audioWithoutAReadableDraftIsStillOffered(broken: String?) async throws {
    let store = RecordingStore(folder: scratch()), id = UUID()
    defer { try? FileManager.default.removeItem(at: store.folder) }
    store.append(tone(16_000), to: "2-0.wav", of: id)
    store.append(tone(32_000), to: "10-0.wav", of: id)
    store.flush()
    if let broken { try Data(broken.utf8).write(to: store.folder(of: id).appendingPathComponent("dictation.json")) }
    let saved = try #require(await store.list().first)
    #expect(saved.seconds == 3 && saved.draft.segments.map(\.file) == ["2-0.wav", "10-0.wav"])
    #expect(await store.load(id)?.audio.mapValues(\.count) == [1: 16_000, 2: 32_000])
}

@Test func audioTheDraftNoLongerNamesGoes() async {
    let store = RecordingStore(folder: scratch()), id = UUID()
    defer { try? FileManager.default.removeItem(at: store.folder) }
    store.append(tone(16_000), to: "1-0.wav", of: id)
    store.write(draft(["1-0.wav"]), of: id)
    store.append(tone(100), to: "1-1.wav", of: id)
    store.write(draft(["1-1.wav"]), of: id)
    store.flush()
    #expect(!FileManager.default.fileExists(atPath: store.folder(of: id).appendingPathComponent("1-0.wav").path))
    #expect(await store.load(id)?.audio[1]?.count == 100)
}

@Test func aDiskThatTakesNothingIsNoticed() throws {
    let folder = scratch(), id = UUID()
    defer { try? FileManager.default.removeItem(at: folder) }
    // A file where the folder should be: every write fails.
    try Data().write(to: folder)
    let store = RecordingStore(folder: folder)
    store.append(tone(16_000), to: "1-0.wav", of: id)
    store.write(draft(["1-0.wav"]), of: id)
    #expect(!store.isIntact(id))
}

@Test func otherFoldersAreLeftAloneAndNotListed() async throws {
    let store = RecordingStore(folder: scratch())
    defer { try? FileManager.default.removeItem(at: store.folder) }
    try FileManager.default.createDirectory(at: store.folder.appendingPathComponent("notes"), withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: store.folder(of: UUID()), withIntermediateDirectories: true)
    #expect(await store.list().isEmpty)
}
