import Foundation
import Testing
@testable import SatzKit

// A recording longer than the provider takes in one request (28.12.2026: half
// an hour through OpenRouter came back as 413 every time, and was lost).
//
// The stand-in provider reads the audio it gets: every second of the test
// recording is a "word", a burst whose level is its number, with a pause after
// it. A word cut in two, missing or sent twice shows in the text.

private let rate = 16_000

/// `words` seconds of speech; every tenth pause is a long one, like the end of
/// a sentence.
private func speech(_ words: Range<Int>) -> [Float] {
    words.flatMap { word -> [Float] in
        let sound = word % 10 == 9 ? rate * 4 / 10 : rate * 8 / 10
        let level = Float(1_000 + word * 20) / 32_767
        return [Float](repeating: level, count: sound) + [Float](repeating: 0, count: rate - sound)
    }
}

private func text(_ words: Range<Int>) -> String { words.map { "w\($0)" }.joined(separator: " ") }

/// Reads the words back out of an upload, a sample every millisecond: a debug
/// build is slow enough at every one of them to hold up the other tests.
private func heard(in body: Data) -> String {
    guard let wav = body.range(of: Data("RIFF".utf8))?.lowerBound else { return "?" }
    return body[wav...].withUnsafeBytes { bytes in
        let count = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: 40, as: UInt32.self))) / 2
        var words: [String] = []
        var length = 0, level = 0
        for index in stride(from: 0, through: count, by: 16) {
            let sample = index < count ? Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 44 + index * 2, as: Int16.self))) : 0
            if sample > 600 { (length, level) = (length + 1, sample) } else if length > 0 {
                words.append("w\((level - 1_000 + 10) / 20)")
                length = 0
            }
        }
        return words.joined(separator: " ")
    }
}

private final class ListeningProvider: URLProtocol, @unchecked Sendable {
    /// What the provider does with an upload: its number, its size and the words in it.
    nonisolated(unsafe) static var answer: (Int, Int, String) -> (status: Int, text: String) = { _, _, words in (200, words) }
    nonisolated(unsafe) static var asked: [String] = []
    private static let lock = NSLock()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var body = Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 1 << 16)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(contentsOf: buffer[..<count]) }
            stream.close()
        }
        let words = heard(in: body)
        let (status, text) = Self.lock.withLock {
            Self.asked.append(words)
            return Self.answer(Self.asked.count, body.count, words)
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: [:])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["text": text]))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}

    static func transcriber(longest: TimeInterval = 20, _ answer: @escaping (Int, Int, String) -> (Int, String)) -> Transcriber {
        self.answer = answer
        asked = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ListeningProvider.self]
        var settings = Transcriber.Settings()
        settings.longest = longest
        settings.shortest = 2
        settings.asksAgain = false
        return Transcriber(settings: settings, session: URLSession(configuration: configuration))
    }
}

@Test func theCutsAreInPausesAndTheEarlierOnesStayWhereTheyAreAsTheRecordingGrows() {
    let all = speech(0 ..< 100)
    let pieces = LongRecording.pieces(all, longest: 20 * rate)
    #expect(pieces.first?.lowerBound == 0 && pieces.last?.upperBound == all.count)
    #expect(zip(pieces, pieces.dropFirst()).allSatisfy { $0.upperBound == $1.lowerBound })
    #expect(pieces.allSatisfy { !$0.isEmpty && $0.count <= 20 * rate })
    // In the long pauses, not between any two words.
    #expect(pieces.dropLast().allSatisfy { all[$0.upperBound] == 0 && ($0.upperBound / rate) % 10 == 9 })

    let later = LongRecording.pieces(all + speech(100 ..< 137), longest: 20 * rate)
    #expect(Array(later.prefix(pieces.count - 1)) == Array(pieces.dropLast()))
}

@Test func whatFitsIsNeverCut() {
    #expect(LongRecording.pieces(speech(0 ..< 20), longest: 20 * rate) == [0 ..< 20 * rate])
    #expect(LongRecording.pieces([], longest: 20 * rate) == [0 ..< 0])
}

@Test(arguments: Provider.allCases) func everyProvidersPieceFitsItsLimit(provider: Provider) {
    let settings = Transcriber.Settings(provider: provider, model: "m", customBaseURL: URL(string: "https://example.com/v1"))
    let wav = 44 + Int(settings.longest) * 32_000
    switch provider {
    case .openRouter: #expect((wav + 2) / 3 * 4 < 50_000_000)
    case .google: #expect((wav + 2) / 3 * 4 < GeminiTranscribe.requestLimit - 1_000_000)
    case .microsoft: #expect(wav < 200_000_000)
    default: #expect(wav < 25_000_000)
    }
}

@Test func piecesThatShareTheLineGetTheTimeForIt() {
    var settings = Transcriber.Settings(provider: .openRouter)
    let tenMinutes = Data(count: 44 + 600 * 32_000)
    #expect(settings.timeout(for: tenMinutes) == 330)
    let alone = Transcriber.backupDelay(after: 2.5, for: tenMinutes)
    settings.sharing = 2
    // Two of them, 26 MB each as JSON, on 1 Mbit/s: 410 seconds.
    #expect(settings.timeout(for: tenMinutes) == 630)
    #expect(Transcriber.backupDelay(after: 2.5, for: tenMinutes, sharing: 2) > alone * 1.9)
}

@Suite(.serialized)
struct LongRecordingTests {

    private func transcribe(_ words: Range<Int>, _ transcriber: Transcriber, heard: HeardPieces = HeardPieces(),
                            progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> String {
        let samples = speech(words)
        return try await transcriber.transcribe(samples: samples, above: try #require(SpeechGate.threshold(for: samples)), apiKey: "k",
                                                heard: heard, progress: progress)
    }

    @Test func aShortRecordingIsOneRequest() async throws {
        let transcriber = ListeningProvider.transcriber { _, _, words in (200, words) }
        #expect(try await transcribe(0 ..< 15, transcriber) == text(0 ..< 15))
        #expect(ListeningProvider.asked.count == 1)
    }

    @Test func aLongOneComesBackWholeAndInOrder() async throws {
        let transcriber = ListeningProvider.transcriber { _, _, words in (200, words) }
        let steps = Steps()
        #expect(try await transcribe(0 ..< 77, transcriber, progress: { steps.add($0, $1) }) == text(0 ..< 77))
        let count = ListeningProvider.asked.count
        #expect(count >= 4)
        #expect(steps.all == (0 ... count).map { "\($0)/\(count)" })
    }

    @Test func aProviderWithALowerLimitGetsSmallerPieces() async throws {
        // 413 over about eight seconds, whatever satz believes the limit to be.
        let transcriber = ListeningProvider.transcriber(longest: 60) { _, size, words in size > 8 * 32_000 ? (413, "") : (200, words) }
        #expect(try await transcribe(0 ..< 50, transcriber) == text(0 ..< 50))
        // Asked again, it does not try the big ones again.
        let heard = HeardPieces()
        _ = try await transcribe(0 ..< 50, transcriber, heard: heard)
        let before = ListeningProvider.asked.count
        #expect(try await transcribe(0 ..< 50, transcriber, heard: heard) == text(0 ..< 50))
        #expect(ListeningProvider.asked.count == before)
    }

    @Test func aRetryAsksOnlyForWhatIsMissing() async throws {
        nonisolated(unsafe) var broken = true
        let transcriber = ListeningProvider.transcriber { _, _, words in
            broken && words.contains("w45") ? (429, "") : (200, words)
        }
        var patient = transcriber
        patient.settings.attempts = 1
        let heard = HeardPieces()
        await #expect(throws: Transcriber.Failure.rateLimited) { try await transcribe(0 ..< 77, patient, heard: heard) }
        let first = ListeningProvider.asked.filter { !$0.contains("w45") }
        broken = false
        #expect(try await transcribe(0 ..< 77, patient, heard: heard) == text(0 ..< 77))
        // Nothing that came back the first time went out again.
        for words in first { #expect(ListeningProvider.asked.filter { $0 == words }.count == 1) }
        // Another model has to hear all of it.
        let before = ListeningProvider.asked.count
        patient.settings.model = "another"
        _ = try await transcribe(0 ..< 77, patient, heard: heard)
        #expect(ListeningProvider.asked.count - before >= 4)
    }

    @Test func aProviderThatIsDownIsNotAskedForEverSmallerPieces() async throws {
        let transcriber = ListeningProvider.transcriber { _, _, _ in (503, "") }
        await #expect(throws: Transcriber.Failure.server(status: 503, message: nil)) { try await transcribe(0 ..< 77, transcriber) }
        // The two under way, whole and then a first half each.
        #expect(ListeningProvider.asked.count <= 4)
    }

    @Test func aFaultIsAskedAboutOnceMoreByItself() async throws {
        var transcriber = ListeningProvider.transcriber { number, _, words in number == 1 ? (502, "") : (200, words) }
        transcriber.settings.asksAgain = true
        #expect(try await transcribe(0 ..< 5, transcriber) == text(0 ..< 5))
        #expect(ListeningProvider.asked.count == 2)
    }

    @Test func aPieceThatComesBackEmptyIsNotPassedOffAsAWholeText() async throws {
        let transcriber = ListeningProvider.transcriber { _, _, words in words.contains("w45") ? (200, "") : (200, words) }
        await #expect(throws: Transcriber.Failure.partMissing) { try await transcribe(0 ..< 77, transcriber) }
        #expect(ListeningProvider.asked.filter { $0.contains("w45") }.count == 2)
    }

    @Test func aLongSilenceInTheMiddleIsNotSent() async throws {
        let transcriber = ListeningProvider.transcriber { _, _, words in (200, words.isEmpty ? "Vielen Dank." : words) }
        let samples = speech(0 ..< 30) + [Float](repeating: 0, count: 60 * rate) + speech(30 ..< 60)
        let threshold = try #require(SpeechGate.threshold(for: samples))
        #expect(try await transcriber.transcribe(samples: samples, above: threshold, apiKey: "k") == text(0 ..< 60))
    }

    @Test func anEmptyAnswerForAWholeRecordingIsAskedForAgainOnRetry() async throws {
        let transcriber = ListeningProvider.transcriber { number, _, words in (200, number == 1 ? "" : words) }
        let heard = HeardPieces()
        #expect(try await transcribe(0 ..< 5, transcriber, heard: heard) == "")
        #expect(try await transcribe(0 ..< 5, transcriber, heard: heard) == text(0 ..< 5))
    }
}

private final class Steps: @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [String] = []
    func add(_ done: Int, _ of: Int) { lock.withLock { steps.append("\(done)/\(of)") } }
    var all: [String] { lock.withLock { steps } }
}
