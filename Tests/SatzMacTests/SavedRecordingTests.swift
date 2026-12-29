import AppKit
import Foundation
import SatzKit
import Testing
@testable import SatzMac

// 28.12.2026: twenty minutes of talking, a provider that refused them, and
// the recording was gone with the next one thrown away. What was said stays
// on disk until its text is out.

private final class RefusingProvider: URLProtocol, @unchecked Sendable {
    /// Status and text for the next requests; then `otherwise`.
    nonisolated(unsafe) static var script: [(status: Int, text: String)] = []
    nonisolated(unsafe) static var otherwise = (status: 401, text: "")
    nonisolated(unsafe) static var delay: TimeInterval = 0
    nonisolated(unsafe) static var requests = 0
    static let host = "recordings.test"

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.requests += 1
        let next = Self.script.isEmpty ? Self.otherwise : Self.script.removeFirst()
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.delay) { [self] in
            let response = HTTPURLResponse(url: request.url!, statusCode: next.status, httpVersion: nil, headerFields: [:])!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["text": next.text]))
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

private final class Microphone: AudioSource, @unchecked Sendable {
    var onLevel: (@Sendable @MainActor (Float) -> Void)?
    var onInputLost: (@Sendable @MainActor () -> Void)?
    var inputLost: Bool { false }
    private let lock = NSLock()
    private var heard: [Float] = []

    func start() async throws {}
    var sampleCount: Int { lock.withLock { heard.count } }
    func samples(from start: Int, to end: Int) -> [Float] {
        lock.withLock { start < min(end, heard.count) ? Array(heard[max(0, start) ..< min(end, heard.count)]) : [] }
    }
    func finishSamples() async -> [Float]? { lock.withLock { defer { heard = [] }; return heard } }
    func cancel() { lock.withLock { heard = [] } }

    /// The room, and nobody talking.
    func hush(_ seconds: Double) {
        lock.withLock { heard += [Float](repeating: 0.0001, count: Int(seconds * 16_000)) }
    }

    /// A second is a second of a loud, changing tone.
    func speak(_ seconds: Double) {
        lock.withLock {
            heard += (0 ..< Int(seconds * 16_000)).map {
                0.3 * sinf(Float($0) * 2 * .pi * 440 / 16_000) * (0.6 + 0.4 * sinf(Float($0) * 2 * .pi * 3 / 16_000))
            }
        }
    }
}

@MainActor
private final class Desk {
    let folder: URL
    let preferences = Preferences(defaults: nil)
    let history = History()
    let discarded = Discarded()
    let recordings: Recordings
    let session: Session
    var microphones: [Microphone] = []
    var delivered: [String] = []

    init(folder: URL? = nil) {
        _ = NSApplication.shared
        // The stand-in folder and key every session test uses, never the real ones.
        Secrets.directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("satz-core-tests-\(ProcessInfo.processInfo.processIdentifier)")
            .appendingPathComponent("keys", isDirectory: true)
        try? Secrets.store("test-key-not-real", for: .custom)
        URLProtocol.registerClass(RefusingProvider.self)
        self.folder = folder ?? FileManager.default.temporaryDirectory.appendingPathComponent("satz-saved-\(UUID().uuidString)", isDirectory: true)
        preferences.provider = .custom
        preferences.customBaseURL = "https://\(RefusingProvider.host)/v1"
        preferences.model = "m"
        preferences.usesReplacements = false
        // Never the Trash of whoever runs the tests.
        recordings = Recordings(folder: self.folder, trash: { try FileManager.default.removeItem(at: $0) })
        session = Session(preferences: preferences, history: history, discarded: discarded, recordings: recordings)
        session.takesEscape = false
        session.writesEvery = .milliseconds(50)
        session.deliverOverride = { [unowned self] in delivered.append($0) }
        session.makeSource = { [unowned self] _ in
            let microphone = Microphone()
            microphones.append(microphone)
            return microphone
        }
    }

    static func provider(_ script: [(Int, String)], otherwise: (Int, String) = (401, ""), delay: TimeInterval = 0) {
        RefusingProvider.script = script.map { (status: $0.0, text: $0.1) }
        RefusingProvider.otherwise = (status: otherwise.0, text: otherwise.1)
        RefusingProvider.delay = delay
        RefusingProvider.requests = 0
    }

    func talk(_ seconds: Double) async {
        session.press()
        #expect(await eventually { self.session.phase == .listening })
        microphones.last?.speak(seconds)
    }

    var isFailed: Bool { if case .failed = session.phase { true } else { false } }

    /// What another start of satz would find.
    func onDisk() async -> [RecordingStore.Saved] {
        // Once what was asked for so far is written: another start comes after it.
        recordings.flush()
        return await RecordingStore(folder: folder).list()
    }

    func clear() { try? FileManager.default.removeItem(at: folder) }
}

@MainActor
private func eventually(_ seconds: Double = 6, _ condition: () async -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(15))
    }
    return await condition()
}

@Suite(.serialized) @MainActor
struct SavedRecordingTests {

    @Test func aRefusedRecordingSurvivesTheNextOneBeingThrownAwayAndIsWrittenLater() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(3)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        // The shortcut starts the next one at once.
        desk.session.press()
        #expect(await eventually { desk.session.phase == .listening })
        #expect(await eventually { desk.recordings.saved.count == 1 })
        #expect(desk.recordings.saved.first?.seconds == 3 && desk.recordings.saved.first?.draft.failure != nil)
        // This is what used to be the end of the first one.
        desk.microphones.last?.speak(1)
        desk.session.discard()
        // Cancelled, not refused: this one leaves nothing.
        #expect(desk.session.phase == .discarded)
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [3] })
        #expect(await eventually { desk.recordings.waiting.map(\.seconds) == [3] })

        Desk.provider([(200, "Alles da.")])
        desk.session.open(try #require(desk.recordings.waiting.first))
        #expect(await eventually { desk.session.plainText() == "Alles da." })
        #expect(desk.session.phase == .paused && desk.recordings.waiting.isEmpty)
        // Not gone before it is out.
        #expect(await desk.onDisk().count == 1)
        desk.session.press()
        #expect(await eventually { desk.delivered == ["Alles da."] })
        #expect(await eventually { await desk.onDisk().isEmpty })
        #expect(RefusingProvider.requests == 1)
    }

    @Test func theCrossOnAFailedCardKeepsTheRecording() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(desk.session.phase == .saved)
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [2] })
        // A second × only closes the notice.
        desk.session.discard()
        #expect(desk.session.phase == .idle)
        #expect(await desk.onDisk().count == 1)
    }

    @Test func retryDeliversAndLeavesNothingBehind() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(401, "")], otherwise: (200, "Doch noch."))
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.retry()
        #expect(await eventually { desk.delivered == ["Doch noch."] })
        #expect(await eventually { await desk.onDisk().isEmpty })
        #expect(desk.recordings.saved.isEmpty)
    }

    @Test func aCrashWhileTalkingLosesOnlyTheLastMoment() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Erster Satz.")])
        await desk.talk(2)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.plainText() == "Erster Satz." })
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.phase == .listening })
        desk.microphones.last?.speak(4)
        // Nothing is said to anyone: the files are simply there.
        #expect(await eventually { await desk.onDisk().first?.seconds == 6 })
        #expect(await desk.onDisk().first?.draft.text == "Erster Satz.")
        // The running one is not offered as a lost one.
        desk.recordings.refresh()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(desk.recordings.saved.isEmpty)
        desk.session.discard()
    }

    @Test func quittingInTheMiddleIsOfferedAtTheNextStartAndTheTextGoesOnWhereItWas() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Erster Satz.")])
        await desk.talk(2)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.plainText() == "Erster Satz." })
        // The next words were to go to the start; none were said yet.
        desk.session.userMovedCaret(to: 0)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.phase == .listening })
        desk.session.quitting()

        let next = Desk(folder: desk.folder)
        Desk.provider([(200, "Ganz vorne.")])
        #expect(await eventually { next.recordings.saved.count == 1 })
        next.session.open(try #require(next.recordings.saved.first))
        #expect(await eventually { next.session.phase == .paused })
        #expect(next.session.plainText() == "Erster Satz." && RefusingProvider.requests == 0)
        next.session.toggleMicrophone()
        #expect(await eventually { next.session.phase == .listening })
        next.microphones.last?.speak(1)
        next.session.press()
        #expect(await eventually { !next.delivered.isEmpty })
        #expect(next.delivered == ["Ganz vorne. Erster Satz."])
        #expect(await eventually { await next.onDisk().isEmpty })
        desk.session.discard()
    }

    // 29.12.2026: every dictation the user had changed their mind about was
    // still on the disk, and stayed there.
    @Test(arguments: [0.5, 3]) func cancellingLeavesNothingOnTheDiskAndUndoStillWorks(seconds: Double) async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Doch gebraucht.")])
        await desk.talk(seconds)
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [seconds] })
        desk.session.discard()
        #expect(desk.session.phase == .discarded)
        #expect(await desk.onDisk().isEmpty)
        #expect(try FileManager.default.contentsOfDirectory(atPath: desk.folder.path).isEmpty)
        #expect(desk.recordings.saved.isEmpty)
        #expect(RefusingProvider.requests == 0, "not sent either")
        desk.session.undoDiscard()
        #expect(await eventually { desk.session.plainText() == "Doch gebraucht." })
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [seconds] })
        desk.session.press()
        #expect(await eventually { desk.delivered == ["Doch gebraucht."] })
        #expect(await desk.onDisk().isEmpty)
    }

    @Test func cancellingWhileItIsWrittenLeavesNothingEither() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([], otherwise: (200, "Zu spät."), delay: 0.3)
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.session.phase == .finishing && RefusingProvider.requests == 1 })
        desk.session.discard()
        #expect(desk.session.phase == .discarded)
        // The answer comes after all, to nobody.
        try? await Task.sleep(for: .milliseconds(600))
        #expect(await desk.onDisk().isEmpty)
        #expect(desk.delivered.isEmpty && desk.recordings.saved.isEmpty)
    }

    @Test func whatEarlierVersionsKeptOfCancelledOnesGoesAndNothingElse() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("satz-saved-\(UUID().uuidString)", isDirectory: true)
        let store = RecordingStore(folder: folder)
        let reasons: [(String?, Bool?)] = [("Discarded", true), ("Verworfen", true), ("Nothing heard", true), ("Not understood", nil), (nil, nil)]
        for (index, (failure, closed)) in reasons.enumerated() {
            let id = UUID()
            store.append([Float](repeating: 0.1, count: (index + 1) * 16_000), to: "1-0.wav", of: id)
            var draft = RecordingStore.Draft(started: Date(timeIntervalSince1970: Double(index)), app: nil)
            draft.segments = [.init(id: 1, file: "1-0.wav", transcribed: 0)]
            draft.failure = failure
            draft.closed = closed
            store.write(draft, of: id)
        }
        store.flush()
        let desk = Desk(folder: folder)
        defer { desk.clear() }
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [5, 4, 3] })
        #expect(await desk.onDisk().map(\.seconds) == [5, 4, 3])
    }

    @Test func undoAfterAFailureGoesOnInTheSameFiles() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(401, ""), (200, "Eins."), (200, "Eins und zwei.")])
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        let id = try #require(await desk.onDisk().first?.id)
        desk.session.undoDiscard()
        #expect(await eventually { desk.session.plainText() == "Eins." })
        #expect(desk.recordings.current == id && desk.recordings.saved.isEmpty)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.phase == .listening })
        desk.microphones.last?.speak(1)
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [3] })
        #expect(await desk.onDisk().first?.draft.closed == nil)
        desk.session.press()
        #expect(await eventually { desk.delivered == ["Eins und zwei."] })
        #expect(await desk.onDisk().isEmpty)
    }

    @Test func undoAfterItsFilesWentToTheTrashWritesThemAgain() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(401, "")], otherwise: (200, "Eins."))
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        let id = try #require(await desk.onDisk().first?.id)
        try FileManager.default.removeItem(at: desk.folder.appendingPathComponent(id.uuidString))
        desk.session.undoDiscard()
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [2] })
        desk.session.discard()
    }

    @Test func undoAfterAFailureThatFailsAgainSaysSo() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        desk.session.undoDiscard()
        #expect(desk.session.phase == .paused)
        // It stayed "paused", as if nothing had been sent.
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(await eventually { desk.recordings.waiting.count == 1 })
    }

    @Test func aTextTheUserDoesNotWantIsNotKeptAsARecording() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Fertig.")])
        await desk.talk(2)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.plainText() == "Fertig." })
        desk.session.discard()
        #expect(desk.session.phase == .discarded && desk.discarded.last?.preview == "Fertig.")
        #expect(await desk.onDisk().isEmpty)
        // Undo still works, from memory, and it is written down again.
        desk.session.undoDiscard()
        #expect(await eventually { await desk.onDisk().map(\.seconds) == [2] })
        desk.session.press()
        #expect(await eventually { desk.delivered == ["Fertig."] })
        #expect(await desk.onDisk().isEmpty)
    }

    @Test func whatSeemedSilentIsKeptAndSentWhenAskedForByName() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Ganz leise.")])
        await desk.talk(0)
        desk.microphones.last?.hush(3)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        #expect(RefusingProvider.requests == 0)
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [3] })
        #expect(desk.recordings.waiting.isEmpty)
        desk.session.discard()
        desk.session.open(try #require(desk.recordings.saved.first))
        #expect(await eventually { desk.session.plainText() == "Ganz leise." })
        desk.session.press()
        #expect(await eventually { desk.delivered == ["Ganz leise."] })
    }

    @Test func silenceAskedForByNameSaysNothingHeardAndStays() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([], otherwise: (200, ""))
        await desk.talk(0)
        desk.microphones.last?.hush(3)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(await eventually { desk.recordings.saved.count == 1 })
        desk.session.open(try #require(desk.recordings.saved.first))
        // Not an empty card that says "Paused".
        #expect(await eventually { desk.isFailed })
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [3] })
    }

    @Test func theShortcutHitByMistakeLeavesNothing() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(0)
        desk.microphones.last?.hush(1)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        #expect(await desk.onDisk().isEmpty)
        desk.session.press()
        #expect(await eventually { desk.session.phase == .listening })
        desk.microphones.last?.hush(1)
        desk.session.discard()
        #expect(desk.session.phase == .discarded)
        #expect(await desk.onDisk().isEmpty)
    }

    @Test func theNextDictationAskedForWhileThisOneFailsStillStarts() async {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([], delay: 0.4)
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.session.phase == .finishing })
        desk.session.press()
        // It used to stop at the error, with the user already talking.
        #expect(await eventually { desk.session.phase == .listening && desk.microphones.count == 2 })
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [2] })
        desk.session.discard()
    }

    @Test func aSavedOneThatFailsAgainSaysSoAndStays() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(await eventually { desk.recordings.saved.count == 1 })
        desk.session.open(try #require(desk.recordings.saved.first))
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(desk.session.phase == .saved)
        #expect(await eventually { desk.recordings.saved.map(\.seconds) == [2] })
    }

    @Test func aDiskThatTakesNothingLeavesTheOldWayBack() async throws {
        let blocked = FileManager.default.temporaryDirectory.appendingPathComponent("satz-blocked-\(UUID().uuidString)")
        try Data().write(to: blocked)
        let desk = Desk(folder: blocked)
        defer { desk.clear() }
        Desk.provider([])
        await desk.talk(2)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        desk.session.discard()
        #expect(desk.session.phase == .discarded)
        #expect(desk.discarded.last?.segments.values.map(\.audio.count) == [32_000])
    }

    @Test func aCorrectedTextIsKeptWithTheAudioThatFollowedIt() async throws {
        let desk = Desk()
        defer { desk.clear() }
        Desk.provider([(200, "Am Freitag.")])
        await desk.talk(2)
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.plainText() == "Am Freitag." })
        // Corrected by hand: what was heard for it is no longer needed.
        #expect(desk.session.userWillEdit(NSRange(location: 3, length: 7)))
        desk.session.text.replaceCharacters(in: NSRange(location: 3, length: 7), with: "Montag")
        desk.session.userDidEdit()
        desk.session.toggleMicrophone()
        #expect(await eventually { desk.session.phase == .listening })
        desk.microphones.last?.speak(1)
        desk.session.press()
        #expect(await eventually { desk.isFailed })
        let saved = try #require(await desk.onDisk().first)
        #expect(saved.draft.text == "Am Montag." && saved.seconds == 1)
    }
}
