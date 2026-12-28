import Foundation

/// A recording longer than a provider takes in one request, sent as a few.
///
/// Cutting costs accuracy (a piece cut mid-sentence came back with 18 % wrong
/// words), so a recording that fits goes out whole, as ever. But OpenRouter
/// refuses a body over 50 MB (`413`, measured 28.12.2026), which is twenty
/// minutes of speech, and refused it the same way on every retry: half an hour
/// of talking could never be written. Past `Transcriber.Settings.longest` it
/// is cut in the longest pause near the end of each stretch, where a sentence
/// ends, and the texts are joined in order.
public enum LongRecording {
    static let sampleRate = 16_000
    /// A breath between words is a tenth of a second; between sentences it is
    /// about half of one. The quietest stretch this long is a real pause.
    private static let pause = 4
    /// How far back from the limit a pause is looked for, in seconds.
    static let searched = 60

    /// The pieces, in order, together exactly `0 ..< samples.count`, none
    /// longer than `longest`. Where a piece ends depends only on the audio up
    /// to there: a recording that goes on keeps its earlier pieces, and
    /// `HeardPieces` does not send them again.
    public static func pieces(_ samples: [Float], longest: Int) -> [Range<Int>] {
        let longest = max(1, longest)
        var pieces: [Range<Int>] = []
        var start = 0
        while samples.count - start > longest {
            let end = start + longest
            let cut = quietest(samples, in: max(start + longest / 2, end - searched * sampleRate) ..< end)
            pieces.append(start ..< cut)
            start = cut
        }
        pieces.append(start ..< samples.count)
        return pieces
    }

    /// Two halves, cut in the best pause of the middle third.
    static func halves(_ samples: [Float], of range: Range<Int>) -> [Range<Int>] {
        let third = range.count / 3
        let cut = quietest(samples, in: range.lowerBound + third ..< range.upperBound - third)
        return [range.lowerBound ..< cut, cut ..< range.upperBound]
    }

    /// The middle of the quietest stretch of `pause` frames in `window`.
    private static func quietest(_ samples: [Float], in window: Range<Int>) -> Int {
        let frame = sampleRate / 10
        let energies: [Float] = stride(from: window.lowerBound, to: window.upperBound - frame + 1, by: frame).map { at in
            var energy: Float = 0
            for index in at ..< at + frame { energy += samples[index] * samples[index] }
            return energy
        }
        // Too short to hold a pause: only tests get here.
        guard energies.count >= pause else { return window.lowerBound + max(1, window.count / 2) }
        var best = 0
        var least = Float.infinity
        for at in 0 ... energies.count - pause {
            let energy = energies[at ..< at + pause].reduce(0, +)
            if energy < least { (least, best) = (energy, at) }
        }
        return window.lowerBound + (best * frame) + pause * frame / 2
    }
}

/// What came back for the pieces of one recording, so a retry after one of
/// them failed sends that one and not the whole half hour again. Good for one
/// recording that only grows at its end; a new one gets its own.
public final class HeardPieces: @unchecked Sendable {
    private struct Key: Hashable {
        let range: Range<Int>
        let asked: String
    }

    private let lock = NSLock()
    private var texts: [Key: String] = [:]
    private var halved: [Key: [Range<Int>]] = [:]

    public init() {}

    func text(_ range: Range<Int>, _ asked: String) -> String? {
        lock.withLock { texts[Key(range: range, asked: asked)] }
    }

    func keep(_ text: String, _ range: Range<Int>, _ asked: String) {
        lock.withLock { texts[Key(range: range, asked: asked)] = text }
    }

    /// The halves of a piece the provider would not take whole.
    func halves(_ range: Range<Int>, _ asked: String) -> [Range<Int>]? {
        lock.withLock { halved[Key(range: range, asked: asked)] }
    }

    func keep(halves: [Range<Int>], of range: Range<Int>, _ asked: String) {
        lock.withLock { halved[Key(range: range, asked: asked)] = halves }
    }
}

/// The pieces of one recording while they are under way.
///
/// A class with a lock on purpose. As an array changed in the task group's own
/// loop, the texts were right in a debug build, and an optimised one (Swift
/// 6.4.4) kept only the last to arrive: 5 of 35 minutes, without an error.
/// `make test-release` runs these tests the way satz ships.
private final class PieceWork: @unchecked Sendable {
    private let lock = NSLock()
    private let progress: (@Sendable (Int, Int) -> Void)?
    private var done: [String?]
    private var started = 0
    private var failure: (any Error)?

    init(count: Int, progress: (@Sendable (Int, Int) -> Void)?) {
        done = [String?](repeating: nil, count: count)
        self.progress = progress
    }

    /// The next piece to send; nil once none is left or one failed.
    func next() -> Int? {
        lock.withLock {
            guard started < done.count, failure == nil else { return nil }
            defer { started += 1 }
            return started
        }
    }

    func finish(_ index: Int, _ text: String) {
        lock.withLock {
            done[index] = text
            // Under the lock, so the steps are told in order.
            progress?(done.count { $0 != nil }, done.count)
        }
    }

    func fail(_ error: any Error) {
        lock.withLock { failure = failure ?? error }
    }

    /// Every piece's text in order, or why there is not one of them.
    func texts() throws -> [String] {
        try lock.withLock {
            if let failure { throw failure }
            // Never a text with a hole in it, whatever went wrong.
            return try done.map { text in
                guard let text else { throw Transcriber.Failure.partMissing }
                return text
            }
        }
    }
}

extension Transcriber {
    /// Pieces on their way at once. More would share the same upload line and
    /// run into their timeouts together.
    private static let lanes = 2

    /// The text of 16 kHz mono samples, however long they are.
    ///
    /// - Parameters:
    ///   - threshold: the recording's own speech level (`SpeechGate.threshold`);
    ///     a piece with nothing above it is not sent.
    ///   - heard: what earlier tries at this recording already brought back.
    ///   - progress: pieces done, and how many there are.
    public func transcribe(samples: [Float], above threshold: Float, apiKey: String, heard: HeardPieces = HeardPieces(),
                           progress: (@Sendable (Int, Int) -> Void)? = nil) async throws -> String {
        let pieces = LongRecording.pieces(samples, longest: Int(settings.longest * Double(LongRecording.sampleRate)))
        guard pieces.count > 1 else {
            return try await text(of: pieces[0], in: samples, above: threshold, apiKey: apiKey, heard: heard, isWhole: true)
        }
        let work = PieceWork(count: pieces.count, progress: progress)
        var sharing = self
        sharing.settings.sharing = Double(Self.lanes)
        let each = sharing
        progress?(0, pieces.count)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0 ..< Self.lanes {
                group.addTask {
                    // One that failed stops the ones not yet sent; the one
                    // still on its way is waited for, so its text is there
                    // for the retry.
                    while let index = work.next() {
                        do {
                            work.finish(index, try await each.text(of: pieces[index], in: samples, above: threshold, apiKey: apiKey,
                                                                   heard: heard, isWhole: false))
                        } catch { work.fail(error) }
                    }
                }
            }
        }
        return Self.joined(try work.texts())
    }

    static func joined(_ texts: [String]) -> String {
        texts.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// One piece's text; in halves when the provider will not take it whole.
    private func text(of range: Range<Int>, in samples: [Float], above threshold: Float, apiKey: String, heard: HeardPieces,
                      isWhole: Bool, mayHalve: Bool = true) async throws -> String {
        let asked = settings.identity
        if let known = heard.text(range, asked) { return known }
        if heard.halves(range, asked) == nil {
            guard isWhole || SpeechGate.hasSpeech(samples[range], above: threshold) else { return "" }
            do {
                let wav = WAVEncoder.encode(samples: Array(samples[range]), sampleRate: LongRecording.sampleRate)
                var text = try await transcribe(wav: wav, apiKey: apiKey)
                if text.isEmpty, !isWhole {
                    // Joined as it is, a piece that came back empty would be
                    // ten minutes missing from the middle of a text that looks
                    // complete. Asked once more, then said; but a cough or a
                    // fan in a long silence has no words to miss.
                    text = try await transcribe(wav: wav, apiKey: apiKey)
                    if text.isEmpty, SpeechGate.seconds(samples[range], above: threshold) > 3, !SpeechGate.isSteady(samples[range]) {
                        throw Failure.partMissing
                    }
                }
                // Never an empty whole: Retry has to ask, not remember it.
                if !text.isEmpty || !isWhole { heard.keep(text, range, asked) }
                return text
            } catch let failure as Failure where failure.halvesHelp && range.count >= Int(2 * settings.shortest) * LongRecording.sampleRate {
                // A provider that is down is asked for one pair of halves, not
                // for ever smaller ones; one with a limit until it takes them.
                guard mayHalve || failure == .tooLarge else { throw failure }
                heard.keep(halves: LongRecording.halves(samples, of: range), of: range, asked)
            }
        }
        var texts: [String] = []
        for half in heard.halves(range, asked) ?? [] {
            texts.append(try await text(of: half, in: samples, above: threshold, apiKey: apiKey, heard: heard, isWhole: false, mayHalve: false))
        }
        return Self.joined(texts)
    }
}

extension Transcriber.Failure {
    /// Whether less audio in one request may get through: over the provider's
    /// limit, or its model did not finish in the time the provider gives it
    /// (OpenRouter: 60 seconds), which comes back as a server fault.
    var halvesHelp: Bool {
        switch self {
        case .tooLarge: true
        case .server(let status, _): status == 408 || (500 ..< 600).contains(status)
        default: false
        }
    }
}

extension Transcriber.Settings {
    /// What a text depends on besides the audio: after a change of provider,
    /// model or word list, a piece is asked for again.
    var identity: String {
        ([baseURL.absoluteString, model, "\(format)", "\(removesFillers)"] + vocabulary).joined(separator: "\u{1F}")
    }
}
