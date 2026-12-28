import AppKit
import Observation
import SatzKit

extension NSAttributedString.Key {
    /// Which recording a stretch of text came from.
    static let satzSegment = NSAttributedString.Key("plus.dpa.satz.segment")
    /// The placeholder "…" where a recording's text will land.
    static let satzMarker = NSAttributedString.Key("plus.dpa.satz.marker")
}

/// One dictation, from the first press of the shortcut to the paste.
///
/// The audio is not cut by satz as long as the provider takes it whole: in
/// tests a piece cut mid-sentence came back with 18% wrong words, once in the
/// wrong language (`LongRecording` has the one exception). So everything said
/// into one spot is one recording. Text appears when the microphone pauses; going
/// on at the same spot extends that recording and sends all of it again, so
/// the model always hears the whole thing. Clicking somewhere else in the text
/// starts a new recording there, which is the user's choice of cut.
@MainActor
@Observable
final class Session {

    enum Phase: Equatable {
        case idle
        /// Opening the microphone, possibly behind the permission dialog.
        case starting
        case listening
        case paused
        /// The shortcut was pressed: the last parts are being sent, then pasted.
        case finishing
        /// Something could not be sent. The audio is kept for another try.
        case failed(String, canRetry: Bool)
        /// Just thrown away; "Rückgängig" is offered for a few seconds.
        case discarded
        /// Closed before there was a text: the recording is on disk, and the
        /// menu and the history offer it again. "Rückgängig" for a moment.
        case saved
        /// Pasting was not possible, so the text waits on the clipboard.
        case clipboard
        /// ⌘V went out and nobody took the text. Offer Copy without guessing
        /// about a second paste, even if the user has turned history off.
        case unconfirmed
        /// The original was pasted because cleanup did not work; the reason
        /// is in the history and the log.
        case notCleaned
    }

    /// A stretch of audio said into one spot, and how much of it the text
    /// shown so far was made from.
    struct Segment {
        var audio: [Float] = []
        var transcribed = 0
        var failure: String?
        /// False when `failure` is one that asking again cannot fix, such as
        /// a recording over the provider's upload limit.
        var retryHelps = true
        /// Counts how often the start of `audio` was dropped (`freeze`), for
        /// the file it is written to.
        var take = 0
        /// What came back for the pieces of a long recording.
        var heard = HeardPieces()
    }

    private(set) var phase: Phase = .idle
    /// Within `.finishing`: the text is with the cleanup model ("Räumt auf").
    private(set) var isCleaning = false
    /// Within `.paused`: the microphone went away on its own and would not
    /// start again ("Mikrofon getrennt"). Going on opens the input there is now.
    private(set) var microphoneLost = false
    /// Enough history to fill the full card's waveform; the pill shows the end.
    private(set) var levels = Array(repeating: Float(0), count: 32)
    /// Recordings on their way to the provider.
    private(set) var inFlight: Set<Int> = []
    /// Pieces of long recordings that are back, and how many there are.
    private var pieces: [Int: (done: Int, of: Int)] = [:]
    /// "2/4" while a recording is on its way in pieces: half an hour takes a
    /// minute or two, and should not look stuck.
    var progress: String? {
        let long = pieces.values.filter { $0.of > 1 }
        guard !long.isEmpty else { return nil }
        return "\(long.map(\.done).reduce(0, +))/\(long.map(\.of).reduce(0, +))"
    }
    /// The card was opened for a saved recording, and its text is on the way.
    var isWritingSaved: Bool { phase == .paused && cameFromDisk && !inFlight.isEmpty }
    private var cameFromDisk = false
    /// Changes whenever the text does, so the card re-measures.
    private(set) var textVersion = 0
    /// Counts only satz's own changes to the text, not the user's typing.
    @ObservationIgnored private(set) var satzEdits = 0

    /// Text or at least a placeholder to show.
    var hasText: Bool {
        _ = textVersion
        return text.length > 0
    }

    /// Text that is more than placeholders.
    var hasRealText: Bool {
        _ = textVersion
        return !plainText().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// Anything a closing card would throw away: text, audio, a microphone
    /// still in its tail, or an answer still on its way.
    private var hasWork: Bool {
        hasRealText || segments.values.contains { !$0.audio.isEmpty } || !stopping.isEmpty || !sends.isEmpty
    }

    /// The card's text. Changed by the user in the text view, by satz in `edit`.
    @ObservationIgnored let text = NSTextStorage()
    /// Where the user last put the caret, nil until they do.
    @ObservationIgnored private(set) var caret: Int?
    /// True while satz edits `text`, so the text view does not take it for the user.
    @ObservationIgnored private(set) var isEditing = false

    @ObservationIgnored var onOpen: () -> Void = {}
    /// The microphone starts: a new dictation, or more after a pause. The card
    /// also opens for messages, which are not a reason to pause the music.
    @ObservationIgnored var onRecord: () -> Void = {}
    /// Test mode: receives the finished text instead of it being pasted.
    @ObservationIgnored var deliverOverride: ((String) -> Void)?
    /// The external paste boundary; injected checks never send real keys.
    @ObservationIgnored private(set) var recoveryText: String?
    @ObservationIgnored var copyText: (String) -> Void = { Clipboard.put($0) }
    @ObservationIgnored var pasteText: @MainActor (String, NSRunningApplication?, AXUIElement?, AXUIElement?, Bool, () -> Bool) async -> Paster.Outcome = {
        await Paster.deliver($0, into: $1, window: $2, field: $3, keepsOnClipboard: $4, shouldPaste: $5)
    }
    @ObservationIgnored var cardHasKeyboard: () -> Bool = { NSApp.keyWindow != nil }
    /// Cleans up the finished text while cleanup is on; the app's runs the
    /// provider in use (`CleanupStore.clean`), tests put in their own.
    @ObservationIgnored var cleaner: (@MainActor (String) async -> CleanupResult)?
    /// The last dictation's cleanup, for test mode's state file.
    @ObservationIgnored private(set) var lastCleanup: CleanupRecord?

    struct CleanupRecord {
        let outcome: String
        let failure: CleanupFailure?
        let original: String
        let cleaned: String?
        let provider: String?
        let model: String?
        let seconds: Double?
    }
    @ObservationIgnored var onClose: () -> Void = {}
    /// The updater closes the small gap before termination is delivered.
    @ObservationIgnored var canBegin: () -> Bool = { true }
    /// Opens the microphone, or test mode's clip; tests put in one they can unplug.
    @ObservationIgnored var makeSource: @MainActor (String?) -> AudioSource = { AudioSources.make(inputDeviceUID: $0) }
    /// Escape discards while recording; off for a test copy.
    @ObservationIgnored var takesEscape = true

    @ObservationIgnored private let preferences: Preferences
    @ObservationIgnored private let history: History
    @ObservationIgnored private let discarded: Discarded
    @ObservationIgnored private let recordings: Recordings?
    @ObservationIgnored private var writingDown: Task<Void, Never>?
    /// What Undo brings back while the card says "Aufnahme gesichert".
    @ObservationIgnored private var justSaved: (snapshot: Discarded.Snapshot, id: UUID)?

    @ObservationIgnored private var segments: [Int: Segment] = [:]
    @ObservationIgnored private var activeID: Int?
    @ObservationIgnored private var nextID = 1
    @ObservationIgnored private var recorder: AudioSource?
    /// Where the active recording's audio starts in `recorder`'s buffer.
    @ObservationIgnored private var liveStart = 0
    @ObservationIgnored private var sends: [Int: Task<Void, Never>] = [:]
    /// How much audio each running send carries, so the same bytes are not
    /// uploaded twice.
    @ObservationIgnored private var sendCovers: [Int: Int] = [:]
    /// Recordings whose last stretch is still in the microphone's tail.
    @ObservationIgnored private var tailing: Set<Int> = []
    /// Stopping the microphone keeps it open for a short tail; these are those.
    @ObservationIgnored private var tails: [Task<Void, Never>] = []
    /// Microphones that are stopping but have not handed over their audio
    /// yet, so a discard in that moment can still keep what they hold.
    @ObservationIgnored private var stopping: [Held] = []

    /// Audio still in a microphone that belongs to a recording.
    private struct Held {
        let id: Int
        let recorder: AudioSource
        let start: Int
        /// Where a new microphone took over, when the user went on talking
        /// before this one's tail was over.
        var end: Int?
    }
    @ObservationIgnored private var finishing: Task<Void, Never>?
    @ObservationIgnored private var closingLater: Task<Void, Never>?
    /// Bumped whenever the whole session is thrown away, so late answers drop.
    @ObservationIgnored private var sessionToken = 0
    /// Bumped by every microphone start, so a start that resolves late drops.
    @ObservationIgnored private var startToken = 0
    /// The shortcut was pressed to finish while the microphone was still opening.
    @ObservationIgnored private var finishWhenOpen = false
    /// Where the keyboard was in `origin` when the dictation started.
    @ObservationIgnored private(set) var originWindow: AXUIElement?
    @ObservationIgnored private(set) var originField: AXUIElement?
    /// Reads where the keyboard is in an app; replaced by tests, which have no
    /// other app's windows to read it from.
    @ObservationIgnored var captureFocus: (NSRunningApplication?) -> (window: AXUIElement?, field: AXUIElement?) = {
        FocusedField.capture(in: $0)
    }
    /// The shortcut was pressed while the last dictation was being written.
    @ObservationIgnored private var startWhenDone = false
    @ObservationIgnored private var transcriptionFailed = false
    /// A delivery interrupted by a newer clipboard copy can be tried again
    /// without asking either model to rewrite the same words again.
    private struct PendingDelivery {
        let output: String
        let original: String?
        let cleanup: CleanupResult?
    }
    @ObservationIgnored private var pendingDelivery: PendingDelivery?
    /// Set by the app, for Escape while the menu bar panel is open.
    @ObservationIgnored var menuIsOpen: () -> Bool = { false }
    @ObservationIgnored var closeMenu: () -> Void = {}
    @ObservationIgnored private var origin: NSRunningApplication?
    @ObservationIgnored private var escape: HotKey?
    @ObservationIgnored private var breathing: Task<Void, Never>?

    init(preferences: Preferences, history: History, discarded: Discarded, recordings: Recordings? = nil) {
        self.recordings = recordings
        self.preferences = preferences
        self.history = history
        self.discarded = discarded
    }

    // MARK: - Shortcut

    /// The shortcut went down.
    func press() {
        switch (preferences.triggerMode, phase) {
        case (_, .idle), (_, .discarded), (_, .clipboard), (_, .unconfirmed), (_, .notCleaned), (_, .saved): begin()
        case (.tap, .listening), (.tap, .paused): finish()
        // Pressed again while the microphone is still opening (a slow
        // Bluetooth headset takes a second): kept, and done once it is open.
        // Ignored, the dictation ran on until the next press.
        case (.tap, .starting): finishWhenOpen = true
        case (_, .failed(_, let canRetry)):
            // Retry sends the same audio. The shortcut starts fresh, with
            // the failed recording kept on disk (or, where that failed, under
            // Restore discarded).
            if canRetry && transcriptionFailed {
                guard canBegin() else { return }
                discard()
                begin()
                return
            }
            // Nothing kept to send ("Kein Schlüssel", "Nichts gehört"): the
            // shortcut starts over instead of failing the same way again.
            // Text on the card counts: starting over wiped it, hand
            // corrections and all, after a microphone failed on resume.
            if canRetry || hasWork { finish() } else { begin() }
        // The next dictation, started while this one is still being written:
        // it begins as soon as this one is out. Ignored, the words said
        // meanwhile were never recorded.
        case (.tap, .finishing): startWhenDone.toggle()
        // Held down: see `release()`, which takes it back if the key comes up
        // before this one is out.
        case (.hold, .finishing): startWhenDone = true
        case (.hold, .paused): resume()
        default: break
        }
    }

    /// The shortcut came up. Only meaningful while holding to talk.
    func release() {
        guard preferences.triggerMode == .hold else { return }
        // Pressed while the last dictation was being written and let go
        // before it was out: nothing was said. A recording that began after
        // the key is up would run until the next press.
        startWhenDone = false
        switch phase {
        case .listening: finish()
        // Let go before the microphone even opened: nothing was said. With
        // earlier text in the card, that text stays, paused; closing threw
        // the whole dictation away.
        case .starting:
            if hasRealText || segments.values.contains(where: { !$0.audio.isEmpty }) || !stopping.isEmpty {
                startToken += 1
                releaseEscape()
                phase = .paused
            } else {
                close()
            }
        default: break
        }
    }

    // MARK: - Card buttons

    /// The microphone button: a pause to think, and back.
    func toggleMicrophone() {
        switch phase {
        case .listening: pause()
        case .paused: resume()
        default: break
        }
    }

    /// The × button and Escape. What has no text yet is kept as a recording,
    /// whatever its length; a text the user does not want is recoverable for a
    /// while: see `undoDiscard` and `restore`.
    func discard() {
        switch phase {
        case .idle: return
        case .discarded, .clipboard, .unconfirmed, .notCleaned, .saved:
            close()
            return
        default: break
        }
        // What was said is kept too, also the part still in the microphone:
        // while listening, everything since the last pause is only there.
        var kept = segments.mapValues { segment in
            var kept = segment
            kept.failure = nil
            return kept
        }
        var held = stopping
        if let recorder, let activeID { held.append(Held(id: activeID, recorder: recorder, start: liveStart)) }
        for piece in held where kept[piece.id] != nil {
            kept[piece.id]?.audio += piece.recorder.samples(from: piece.start, to: piece.end ?? piece.recorder.sampleCount)
        }
        let snapshot = Discarded.Snapshot(
            text: NSAttributedString(attributedString: text),
            segments: kept,
            activeID: activeID,
            nextID: nextID,
            origin: origin,
            preview: plainText()
        )
        // Closing the card does not throw away what has no text yet. It went
        // into memory, until the next one: half an hour of talking was lost
        // that way, to a provider that refused it or to one Escape too many.
        let isUnwritten = kept.values.contains { $0.audio.count > $0.transcribed } && !Self.isSlip(kept.values.map(\.audio))
        if let recordings, let id = recordings.current, recordings.isKept || isUnwritten {
            recordings.close(because: de("Verworfen", en: "Discarded"))
            if isOnDisk() {
                Log.note("closed while \(phase), the recording is kept")
                stopEverything()
                reset()
                recordings.release()
                justSaved = (snapshot, id)
                phase = .saved
                closeLater(after: .seconds(5))
                return
            }
        }
        Log.note("discarded while \(phase)")
        stopEverything()
        reset()
        let hasContent = !snapshot.preview.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || snapshot.segments.values.contains { !$0.audio.isEmpty }
        // What could not be saved whole is still better than nothing.
        if recordings?.isKept == true { recordings?.release() } else { recordings?.forget() }
        guard hasContent else {
            close()
            return
        }
        discarded.keep(snapshot)
        phase = .discarded
        closeLater(after: .seconds(5))
    }

    /// The shortcut hit by mistake: under two seconds, and nothing said.
    private static func isSlip(_ audio: [[Float]]) -> Bool {
        audio.map(\.count).reduce(0, +) < 2 * 16_000 && !audio.contains { SpeechGate.hasSpeech($0) }
    }

    /// "Rückgängig", while the card still says "Verworfen" or "Aufnahme gesichert".
    func undoDiscard() {
        if phase == .saved, let (snapshot, id) = justSaved {
            return restore(snapshot, keepingOrigin: true, saved: id)
        }
        guard phase == .discarded, let snapshot = discarded.take() else { return }
        restore(snapshot, keepingOrigin: true)
    }

    /// Whether a discarded dictation can come back now: not over one that is
    /// still going.
    var canRestore: Bool {
        canBegin() && (phase == .idle || phase == .discarded || phase == .clipboard || phase == .unconfirmed || phase == .notCleaned || phase == .saved)
    }

    /// Brings a discarded dictation back, paused, from the card or the menu.
    /// - Parameter keepingOrigin: the card's own Undo goes back to where it
    ///   was started; "Zurückholen" from the menu pastes where the user is now.
    /// - Parameters:
    ///   - saved: the recording the card has just let go of, for Undo.
    ///   - recording: the one from the list the snapshot was made from.
    func restore(_ snapshot: Discarded.Snapshot, keepingOrigin: Bool = false, saved: UUID? = nil, recording: Recordings.Loaded? = nil) {
        guard canRestore else { return }
        closingLater?.cancel()
        stopEverything()
        reset()
        edit { text.setAttributedString(snapshot.text) }
        segments = snapshot.segments
        activeID = snapshot.activeID
        nextID = snapshot.nextID
        let before = origin
        origin = keepingOrigin ? snapshot.origin ?? Self.frontmostOtherApp() : Self.frontmostOtherApp() ?? snapshot.origin
        // Undo straight after the × keeps the window and field the dictation
        // started in: the card still has them, and cleared, the paste went to
        // whichever window of the app was in front by then.
        if !keepingOrigin {
            (originWindow, originField) = captureFocus(origin)
        } else if origin?.processIdentifier != before?.processIdentifier {
            // The card closed since, and forgot where the keyboard was.
            (originWindow, originField) = (nil, nil)
        }
        if let activeID, markerRange(activeID) == nil {
            self.activeID = newSegment(at: text.length)
        }
        cameFromDisk = recording != nil
        if let recording {
            recordings?.resume(recording)
        } else if saved.map({ recordings?.takeBack($0) == true }) != true {
            recordings?.begin(app: origin?.localizedName)
        }
        phase = .paused
        onOpen()
        breathe()
        writeDown()
        // Anything that was on its way when it was thrown away goes again.
        for (id, segment) in segments where segment.audio.count > segment.transcribed {
            send(id)
        }
        watchRestored()
    }

    /// A recording from the list, back on the card and on its way to the
    /// provider in use now. Its text waits there, like a restored one's, for
    /// the shortcut: a minute later nobody knows which field it would hit.
    func open(_ saved: RecordingStore.Saved) {
        guard canRestore, let recordings else { return }
        Task {
            guard let loaded = await recordings.load(saved), canRestore else { return }
            Log.note(String(format: "saved recording opened, %.1f s", saved.seconds))
            restore(Self.snapshot(of: loaded), recording: loaded)
        }
    }

    /// Says how it went once everything a restored card sent is back. Nobody
    /// has pressed anything, so nothing else would: a second failure looked
    /// like a pause.
    private func watchRestored() {
        let token = sessionToken
        Task {
            while let next = sends.values.first {
                await next.value
                guard token == sessionToken else { return }
            }
            guard token == sessionToken, phase == .paused, stopping.isEmpty else { return }
            if let failure = segments.values.compactMap(\.failure).first { return fail(failure) }
            if cameFromDisk, !hasRealText { nothingHeard() }
        }
    }

    private static func snapshot(of loaded: Recordings.Loaded) -> Discarded.Snapshot {
        let text = NSMutableAttributedString()
        for run in loaded.draft.runs {
            if let id = run.marker {
                text.append(marker(for: id))
            } else {
                var attributes = textAttributes
                if let id = run.segment { attributes[.satzSegment] = id }
                text.append(NSAttributedString(string: run.text, attributes: attributes))
            }
        }
        var segments: [Int: Segment] = [:]
        for saved in loaded.draft.segments {
            let audio = loaded.audio[saved.id] ?? []
            let take = saved.file.split(separator: "-").last.flatMap { Int($0.dropLast(4)) } ?? 0
            // "Nothing heard" counts as written, and is what the user wants
            // tried again.
            let hasText = loaded.draft.runs.contains { $0.segment == saved.id }
            segments[saved.id] = Segment(audio: audio, transcribed: hasText ? min(saved.transcribed, audio.count) : 0, take: take)
        }
        // A spot nothing was said into yet has no file, but the next words go
        // there: without its recording they would be dropped.
        for id in loaded.draft.runs.compactMap(\.marker) + [loaded.draft.activeID].compactMap({ $0 }) where segments[id] == nil {
            segments[id] = Segment()
        }
        return Discarded.Snapshot(text: text, segments: segments, activeID: loaded.draft.activeID, nextID: loaded.draft.nextID,
                                  origin: nil, preview: loaded.draft.text)
    }

    /// "Nochmal" after a failure.
    func retry() {
        guard case .failed(_, true) = phase else { return }
        finish()
    }

    // MARK: - Text view

    /// The user moved the caret. A click while listening moves the insertion
    /// point: what was said so far goes where it was meant, the rest goes
    /// here. Any move counts for where to go on after a pause.
    func userMovedCaret(to location: Int, byClick: Bool = true) {
        caret = location
        guard byClick, phase == .listening, let recorder, let id = activeID, !isAtMarker(location, of: id) else { return }
        let end = recorder.sampleCount
        append(recorder.samples(from: liveStart, to: end), to: id)
        liveStart = end
        activeID = newSegment(at: location)
        caret = nil
        send(id)
        // Two clicks inside one audio buffer leave nothing to send.
        removeMarkerIfDone(id)
    }

    /// The user is about to change `range`. False refuses the change.
    func userWillEdit(_ range: NSRange) -> Bool {
        switch phase {
        case .finishing, .discarded, .clipboard, .unconfirmed, .notCleaned, .saved, .idle: return false
        default: break
        }
        // The placeholders are satz's, not part of the text, and typing
        // inside one would split it in two.
        // Select All in the native editor includes the invisible bookkeeping
        // behind the ellipsis. Once paused audio is final, replacing the whole
        // draft can safely remove it. Resume will create a fresh marker.
        if containsMarker(range) {
            guard phase == .paused, range.location == 0, range.length == text.length,
                  stopping.isEmpty, inFlight.isEmpty,
                  segments.values.allSatisfy({ $0.failure == nil && $0.audio.count == $0.transcribed }) else { return false }
        } else if isInsideMarker(range.location) { return false }
        for id in segments.keys where touches(range, segment: id) {
            freeze(id)
        }
        return true
    }

    func userDidEdit() {
        pendingDelivery = nil
        textVersion += 1
    }

    // MARK: - Steps

    private func begin() {
        guard canBegin() else { return }
        closingLater?.cancel()
        stopEverything()
        reset()
        origin = Self.frontmostOtherApp()
        (originWindow, originField) = captureFocus(origin)
        // Checked before recording: finding out there is no key, or no model,
        // once you have finished speaking loses the whole message.
        if let missing = missingForProvider() {
            phase = .failed(missing, canRetry: false)
            onOpen()
            closeLater(after: .seconds(5))
            return
        }
        // Whisper takes seconds to load; it does that while you speak.
        if !preferences.provider.needsKey {
            LocalModels.shared.warmUp(preferences.model, language: preferences.spokenLanguage)
        }
        activeID = newSegment(at: 0)
        recordings?.begin(app: origin?.localizedName)
        Log.note("dictation started, for \(origin?.localizedName ?? "?")")
        onOpen()
        breathe()
        writeDown()
        startRecording()
    }

    /// What keeps the provider from working, in two or three words.
    private func missingForProvider() -> String? {
        let provider = preferences.provider
        if provider.needsKey {
            guard Secrets.exists(for: provider) else { return Transcriber.Failure.noKey.short }
            // A custom endpoint has neither a default address nor a default model.
            if preferences.isEndpointMissing {
                // One that is typed is not "missing": it is refused, and the
                // card should not send the user to type it again.
                return preferences.missing(provider, hasKey: true).contains(.addressRefused)
                    ? de("Adresse geht nicht", en: "Address won't work") : de("Adresse fehlt", en: "Address missing")
            }
            if preferences.isModelMissing { return de("Modell fehlt", en: "Model missing") }
            return nil
        }
        switch LocalModels.shared.state(of: preferences.model, language: preferences.spokenLanguage) {
        case .ready: return nil
        case .downloading, .preparing: return de("Modell lädt noch", en: "Model still loading")
        default: return de("Modell fehlt", en: "Model missing")
        }
    }

    private func startRecording() {
        startToken += 1
        let mine = startToken
        finishWhenOpen = false
        phase = .starting
        onRecord()
        levels = Array(repeating: 0, count: levels.count)
        holdEscape()
        microphoneLost = false

        let recorder = makeSource(preferences.inputDeviceUID)
        recorder.onLevel = { [weak self] level in self?.push(level) }
        recorder.onInputLost = { [weak self, weak recorder] in
            guard let self, let recorder else { return }
            microphoneStopped(recorder)
        }

        Task {
            do {
                try await recorder.start()
            } catch {
                guard mine == startToken else { return }
                releaseEscape()
                phase = .failed(error.localizedDescription, canRetry: false)
                // Anything worth keeping stays, so the card stays for the
                // shortcut or ×; text still on its way arrives on it.
                if !hasWork { closeLater(after: .seconds(5)) }
                return
            }
            // Thrown away while the permission dialog was up: close the
            // microphone that just opened rather than leave it running.
            guard mine == startToken, phase == .starting else {
                recorder.cancel()
                return
            }
            self.recorder = recorder
            liveStart = 0
            // A microphone still in its tail from a pause stops counting here,
            // or the moment both were open would be in the text twice.
            for index in stopping.indices where stopping[index].end == nil {
                stopping[index].end = stopping[index].recorder.sampleCount
            }
            phase = .listening
            // Gone again before this was listening: its notice found no one.
            if recorder.inputLost { microphoneStopped(recorder) }
            if finishWhenOpen {
                finishWhenOpen = false
                finish()
            }
        }
    }

    private func pause() {
        guard phase == .listening, let recorder, let id = activeID else { return }
        self.recorder = nil
        phase = .paused
        releaseEscape()
        levels = Array(repeating: 0, count: levels.count)
        let start = liveStart
        let token = sessionToken
        tailing.insert(id)
        stopping.append(Held(id: id, recorder: recorder, start: start))
        tails.append(Task {
            // The tail keeps the last word.
            let samples = await recorder.finishSamples() ?? []
            guard token == sessionToken else { return }
            let end = stopping.first { $0.recorder === recorder }?.end ?? samples.count
            stopping.removeAll { $0.recorder === recorder }
            tailing.remove(id)
            append(Array(samples[min(start, end, samples.count) ..< min(end, samples.count)]), to: id)
            send(id)
            removeMarkerIfDone(id)
        })
    }

    /// The microphone stopped on its own and neither it nor the system's
    /// input would start again (unplugged mid-sentence). It used to go quiet
    /// with the card still "listening", and every word after it was lost.
    /// Now paused like the pause button, so what it heard is kept and
    /// written; going on opens whatever input there is now, finishing sends
    /// what was recorded. The same on Windows and Linux.
    private func microphoneStopped(_ lost: AudioSource) {
        if lost === recorder, phase == .listening {
            Log.note("microphone lost while listening, paused")
            pause()
            microphoneLost = true
        } else if phase == .paused, !microphoneLost, stopping.contains(where: { $0.recorder === lost }) {
            // Gone in a pause's tail: what it heard still comes, and the
            // card says why the next words will come from another input.
            Log.note("microphone lost in a pause")
            microphoneLost = true
        }
    }

    private func resume() {
        guard canBegin(), phase == .paused else { return }
        if let caret, let id = activeID, !isAtMarker(caret, of: id) {
            activeID = newSegment(at: caret)
            // The old spot gets nothing more; its placeholder can go.
            removeMarkerIfDone(id)
        } else if activeID == nil || markerRange(activeID!) == nil {
            activeID = newSegment(at: caret ?? text.length)
        }
        caret = nil
        startRecording()
    }

    private func finish() {
        switch phase {
        case .listening, .paused, .failed: break
        default: return
        }
        phase = .finishing
        transcriptionFailed = false
        microphoneLost = false
        releaseEscape()
        if let pendingDelivery {
            deliver(pendingDelivery.output, original: pendingDelivery.original, cleanup: pendingDelivery.cleanup)
            return
        }
        // A saved recording was opened from satz's menu or window, minutes
        // ago perhaps: the shortcut says where its text goes.
        if cameFromDisk {
            origin = Self.frontmostOtherApp() ?? origin
            (originWindow, originField) = captureFocus(origin)
        }
        let recorder = self.recorder
        self.recorder = nil
        let id = activeID
        let start = liveStart
        let pending = tails
        tails = []
        let token = sessionToken
        if let recorder, let id { stopping.append(Held(id: id, recorder: recorder, start: start)) }

        finishing = Task {
            for tail in pending { await tail.value }
            if let recorder, let id {
                let samples = await recorder.finishSamples() ?? []
                guard token == sessionToken else { return }
                stopping.removeAll { $0.recorder === recorder }
                append(Array(samples.dropFirst(start)), to: id)
            }
            guard token == sessionToken else { return }
            // All of it on disk before any of it is sent.
            saveToDisk()
            for (id, segment) in segments where segment.audio.count > segment.transcribed || segment.failure != nil {
                send(id)
            }
            while let next = sends.values.first {
                await next.value
                guard token == sessionToken else { return }
            }
            if let failure = segments.values.compactMap(\.failure).first {
                fail(failure)
                // The next dictation was asked for while this one was being
                // written: it starts, and this one waits on disk. It used to
                // be forgotten, and the user talked to a card with an error.
                guard startWhenDone, recordings?.isKept == true, isOnDisk() else { return }
                discard()
                begin()
                return
            }
            // Spaces only: a line break at either end was said ("neue Zeile"),
            // and a list dictated item by item needs it. This, with the
            // replacements and the user's own edits, is what gets cleaned up.
            let output = plainText().trimmingCharacters(in: .whitespaces)
            guard !output.isEmpty, preferences.cleansText, let cleaner else { return deliver(output) }
            // Still "finishing": Escape, × and the shortcut work as while
            // writing, and a discard drops the answer when it comes.
            isCleaning = true
            let result = await cleaner(output)
            guard token == sessionToken else { return }
            isCleaning = false
            deliver(result.text, original: output, cleanup: result)
        }
    }

    /// Something could not be transcribed. "Nochmal" only where the same audio
    /// can get through: a recording over the provider's limit never does.
    private func fail(_ failure: String) {
        transcriptionFailed = true
        recordings?.keep(because: failure)
        phase = .failed(failure, canRetry: !segments.values.contains { $0.failure != nil && !$0.retryHelps })
        saveToDisk()
    }

    /// The recording stays all the same: the level that counts as speech may
    /// be wrong about a quiet microphone. Asked for again from the list, it is
    /// sent whatever its level.
    private func nothingHeard() {
        let audio = segments.values.map(\.audio)
        let heard = de("Nichts gehört", en: "Nothing heard")
        Log.note(String(format: "nothing heard in %.1f s of audio", Double(audio.map(\.count).reduce(0, +)) / 16_000))
        if Self.isSlip(audio), recordings?.isKept != true {
            recordings?.forget()
        } else {
            recordings?.close(because: heard)
            saveToDisk()
            recordings?.release()
        }
        reset()
        phase = .failed(heard, canRetry: false)
        closeLater(after: .seconds(3))
    }

    /// Pastes `output`, the cleaned text or the original. `cleanup` is nil
    /// while cleanup is off.
    private func deliver(_ output: String, original: String? = nil, cleanup: CleanupResult? = nil) {
        let window = originWindow, field = originField
        // This dictation's, or none: test mode's dump must not show an earlier one's.
        lastCleanup = cleanup.flatMap { cleanup in
            original.map {
                CleanupRecord(outcome: cleanup.failure?.code ?? "ok", failure: cleanup.failure, original: $0,
                              cleaned: cleanup.cleaned, provider: cleanup.provider?.rawValue, model: cleanup.model,
                              seconds: cleanup.seconds)
            }
        }
        guard !output.isEmpty else {
            let startNext = startWhenDone
            nothingHeard()
            if startNext { begin() }
            return
        }
        let origin = self.origin
        // The card had the keyboard if the user clicked into its text.
        let cardHadKeyboard = cardHasKeyboard()
        let cleaned = cleanup.map { $0.outcome() }
        let notCleaned = cleanup?.failure != nil
        if let deliverOverride {
            let startNext = startWhenDone
            recordings?.forget()
            close()
            deliverOverride(output)
            // Test mode keeps its own history file, so this never reaches the user's.
            history.add(output, app: origin?.localizedName, pasted: true, original: original, cleanup: cleaned)
            if history.storageFailure != nil { tellHistoryNotSaved() }
            else if notCleaned { tellNotCleaned() }
            if startNext { begin() }
            return
        }
        // Hide the card to give the keyboard back, but keep the draft and
        // audio until the delivery has a recoverable outcome.
        onClose()
        // A click in the editor gave the card the keyboard. Give the
        // original app time to take it back before the final focus check.
        if cardHadKeyboard { origin?.activate() }
        let token = sessionToken
        Task {
            if cardHadKeyboard { try? await Task.sleep(for: .milliseconds(150)) }
            guard token == sessionToken, phase == .finishing else { return }
            await paste(output, into: origin, window: window, field: field, original: original, cleanup: cleanup)
        }
    }

    private func paste(_ output: String, into origin: NSRunningApplication?, window: AXUIElement?, field: AXUIElement?,
                       original: String? = nil, cleanup: CleanupResult? = nil) async {
        // Which app is in front at the moment of ⌘V tells whether a paste
        // that did not arrive went to the wrong place or nowhere. Never the text.
        let front = NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"
        let token = sessionToken
        let outcome = await pasteText(output, origin, window, field, preferences.keepsOnClipboard, {
            token == self.sessionToken && self.phase == .finishing
        })
        let cleaned = cleanup.map { $0.outcome() }
        // Paster runs the main loop while bringing the destination back. A
        // discard or another session in that interval owns the card now.
        guard token == sessionToken, phase == .finishing else {
            if case .notPasted = outcome { return }
            history.add(output, app: origin?.localizedName, pasted: outcome == .pasted, original: original, cleanup: cleaned, pasteUnconfirmed: outcome == .unconfirmed)
            return
        }
        if case .notPasted(let reason) = outcome {
            pendingDelivery = PendingDelivery(output: output, original: original, cleanup: cleanup)
            startWhenDone = false
            phase = .failed(reason, canRetry: true)
            onOpen()
            return
        }
        let startNext = startWhenDone
        recordings?.forget()
        close()
        Log.note("paste: \(outcome == .pasted ? "sent ⌘V" : outcome == .unconfirmed ? "unconfirmed" : "clipboard only") into \(origin?.localizedName ?? "?"), front was \(front), \(output.count) characters")
        history.add(output, app: origin?.localizedName, pasted: outcome == .pasted, original: original, cleanup: cleaned, pasteUnconfirmed: outcome == .unconfirmed)
        if outcome == .unconfirmed {
            showUnconfirmed(output)
        } else if case .clipboardOnly(let reason) = outcome {
            Log.note(reason)
            // A new dictation started in the moment before: it stays.
            guard phase == .idle else { return }
            // ⌘V is the more urgent thing to say; why it was not cleaned up
            // is in the history.
            phase = .clipboard
            onOpen()
            closeLater(after: .seconds(3))
        } else if history.storageFailure != nil {
            tellHistoryNotSaved()
        } else if cleaned != nil, cleaned != "ok" {
            tellNotCleaned()
        }
        if startNext { begin() }
    }

    func showUnconfirmed(_ text: String) {
        guard phase == .idle else { return }
        recoveryText = text
        phase = .unconfirmed
        onOpen()
        // With history disabled there is no other way back to this text.
        if history.limit > 0 { closeLater(after: .seconds(8)) }
    }

    func copyUnconfirmed() {
        guard phase == .unconfirmed, let recoveryText else { return }
        copyText(recoveryText)
        self.recoveryText = nil
        phase = .clipboard
        closeLater(after: .seconds(3))
    }

    /// "Nicht aufgeräumt" for a moment after the paste, like the clipboard's
    /// notice: never over a dictation that started meanwhile.
    private func tellNotCleaned() {
        guard phase == .idle else { return }
        phase = .notCleaned
        onOpen()
        closeLater(after: .seconds(3))
    }

    private func tellHistoryNotSaved() {
        guard phase == .idle, let message = history.storageWarningTitle else { return }
        // Delivery is complete and its draft has been cleared. This notice
        // offers no Retry and can never send those words a second time.
        phase = .failed(message, canRetry: false)
        onOpen()
        closeLater(after: .seconds(5))
    }

    // MARK: - Sending

    private func send(_ id: Int) {
        guard var segment = segments[id], segment.audio.count > segment.transcribed || segment.failure != nil,
              !segment.audio.isEmpty else { return }
        // Already on its way with exactly this audio: let it arrive.
        if sends[id] != nil, sendCovers[id] == segment.audio.count, segment.failure == nil { return }
        sends[id]?.cancel()
        segment.failure = nil
        segment.retryHelps = true
        segments[id] = segment

        let audio = segment.audio
        let covered = audio.count
        let heard = segment.heard
        // One the user asks for by name goes out even if it seems silent.
        let isAskedFor = cameFromDisk
        let settings = preferences.transcriberSettings
        let rules = preferences.activeReplacements
        let provider = preferences.provider
        let model = preferences.model
        let spoken = preferences.spokenLanguage
        let token = sessionToken
        inFlight.insert(id)
        sendCovers[id] = covered
        let started = Date()

        sends[id] = Task {
            let result: Result<String, Error>
            var sent = true
            if !provider.needsKey {
                do {
                    result = .success(try await LocalModels.shared.transcribe(audio, model: model, language: spoken, vocabulary: settings.vocabulary))
                } catch {
                    result = .failure(error)
                }
            } else if let key = Secrets.read(for: provider), !key.isEmpty {
                // Silence is not uploaded: Whisper-class models make up an
                // answer for it ("Vielen Dank."), and the room's sound is
                // nobody else's business. The local models do the same.
                let threshold = await Task.detached { SpeechGate.threshold(for: audio) ?? (isAskedFor ? 0 : nil) }.value
                if let threshold {
                    do {
                        result = .success(try await Transcriber(settings: settings).transcribe(
                            samples: audio, above: threshold, apiKey: key, heard: heard,
                            progress: { [weak self] done, of in
                                Task { @MainActor in
                                    guard let self, token == self.sessionToken, self.sendCovers[id] == covered else { return }
                                    self.pieces[id] = (done, of)
                                }
                            }
                        ))
                    } catch {
                        result = .failure(error)
                    }
                } else {
                    sent = false
                    result = .success("")
                }
            } else {
                result = .failure(Transcriber.Failure.noKey)
            }
            guard !Task.isCancelled, token == sessionToken else { return }
            inFlight.remove(id)
            sends[id] = nil
            sendCovers[id] = nil
            pieces[id] = nil
            if sent {
                Log.note(String(format: "sent %.1f s of audio, answer after %.1f s", Double(covered) / 16_000, Date().timeIntervalSince(started)))
            } else {
                Log.note(String(format: "no speech in %.1f s of audio, not sent", Double(covered) / 16_000))
            }
            switch result {
            case .success(let raw):
                let transcript = Replacements.apply(rules, to: raw)
                // Nothing back for audio with speech in it is a failure, not
                // silence: applied, it wiped the text this spot already had,
                // and "Nichts gehört" then threw the audio away.
                // A spoken formatting command can intentionally produce only
                // newlines. An empty provider answer still needs a retry.
                let lineBreak = !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && transcript.contains("\n")
                if !lineBreak, transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, SpeechGate.hasSpeech(audio) {
                    Log.note(String(format: "empty answer for %.1f s of speech, kept for another try", Double(covered) / 16_000))
                    segments[id]?.failure = de("Nichts verstanden", en: "Not understood")
                } else {
                    apply(transcript, to: id, covering: covered)
                }
            case .failure(let error):
                Log.note("transcription failed: \(error.localizedDescription)")
                // Said as precisely as it is known: a bare "Fehler" left the
                // user retrying something that could not work.
                segments[id]?.failure = (error as? Transcriber.Failure)?.short ?? (error as? LocalModels.Failure)?.short
                    ?? (provider.needsKey ? de("Fehler", en: "Error") : de("Modell-Fehler", en: "Model error"))
                segments[id]?.retryHelps = (error as? Transcriber.Failure)?.retryHelps ?? true
            }
        }
    }

    /// Puts a recording's text where it belongs: over its previous text, or at
    /// its placeholder.
    private func apply(_ transcript: String, to id: Int, covering count: Int) {
        guard var segment = segments[id] else { return }
        let target: NSRange
        if let existing = segmentRange(id) {
            target = existing
        } else if let marker = markerRange(id) {
            target = NSRange(location: marker.location, length: 0)
        } else {
            target = NSRange(location: text.length, length: 0)
        }
        let marker = markerRange(id)
        let skip = marker.map { $0.location == NSMaxRange(target) ? $0.length : 0 } ?? 0
        let piece = TextFitting.fit(transcript, into: text.string as NSString, at: target, skipping: skip)
        var attributes = Self.textAttributes
        attributes[.satzSegment] = id
        edit { text.replaceCharacters(in: target, with: NSAttributedString(string: piece, attributes: attributes)) }
        moveCaret(replacing: target, with: (piece as NSString).length)
        segment.transcribed = count
        segments[id] = segment
        removeMarkerIfDone(id)
        fadeIn(id)
    }

    /// New text arrives in the accent colour and settles into the text colour
    /// over a third of a second, instead of popping in.
    private func fadeIn(_ id: Int) {
        let token = sessionToken
        Task {
            let from = NSColor(Theme.dark.accent), to = NSColor(Theme.dark.ink)
            for step in 0 ... 8 {
                guard token == sessionToken, let range = segmentRange(id) else { return }
                let color = from.blended(withFraction: CGFloat(step) / 8, of: to) ?? to
                text.addAttribute(.foregroundColor, value: color, range: range)
                try? await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// The "…" placeholders breathe while the card is open, so it reads as
    /// working rather than stuck.
    private func breathe() {
        guard breathing == nil else { return }
        breathing = Task {
            var bright = true
            while !Task.isCancelled, phase != .idle {
                bright.toggle()
                let color = NSColor(Theme.dark.accent).withAlphaComponent(bright ? 1 : 0.35)
                text.enumerateAttribute(.satzMarker, in: NSRange(location: 0, length: text.length)) { value, range, _ in
                    if value != nil { text.addAttribute(.foregroundColor, value: color, range: range) }
                }
                try? await Task.sleep(for: .milliseconds(600))
            }
            breathing = nil
        }
    }

    // MARK: - On disk

    /// How much talking a crash can cost.
    @ObservationIgnored var writesEvery = Duration.seconds(5)

    /// Writes the dictation down while the card is open.
    private func writeDown() {
        guard recordings != nil, writingDown == nil else { return }
        writingDown = Task {
            while !Task.isCancelled, phase != .idle {
                try? await Task.sleep(for: writesEvery)
                saveToDisk()
            }
            writingDown = nil
        }
    }

    /// Brings the files up to what was said and written until now. Cheap when
    /// little is new: only that is copied, and written off the main thread.
    /// False when there was a moment it could not (see below).
    @discardableResult
    private func saveToDisk() -> Bool {
        guard let recordings, recordings.current != nil else { return false }
        var held = stopping
        if let recorder, let activeID { held.append(Held(id: activeID, recorder: recorder, start: liveStart)) }
        let pieces = segments.compactMap { id, segment -> Recordings.Piece? in
            let live = held.filter { $0.id == id }.map { (recorder: $0.recorder, range: $0.start ..< max($0.start, $0.end ?? $0.recorder.sampleCount)) }
            // One that has handed its audio over but whose task has not run
            // yet: a moment later it is in the segment, in its place.
            guard live.allSatisfy({ $0.range.upperBound <= max($0.range.lowerBound, $0.recorder.sampleCount) }) else { return nil }
            return Recordings.Piece(id: id, take: segment.take, transcribed: segment.transcribed,
                                    count: segment.audio.count + live.map(\.range.count).reduce(0, +)) { wanted in
                var samples = Array(segment.audio[min(wanted.lowerBound, segment.audio.count) ..< min(wanted.upperBound, segment.audio.count)])
                var offset = segment.audio.count
                for (recorder, range) in live {
                    let from = max(wanted.lowerBound - offset, 0), to = min(wanted.upperBound - offset, range.count)
                    if from < to { samples += recorder.samples(from: range.lowerBound + from, to: range.lowerBound + to) }
                    offset += range.count
                }
                return samples
            }
        }
        guard pieces.count == segments.count else { return false }
        var runs: [RecordingStore.Draft.Run] = []
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, range, _ in
            let run = RecordingStore.Draft.Run(text: (text.string as NSString).substring(with: range),
                                               segment: attributes[.satzSegment] as? Int, marker: attributes[.satzMarker] as? Int)
            // Colours split a stretch too, while new text fades in.
            if let last = runs.last, last.segment == run.segment, last.marker == run.marker {
                runs[runs.count - 1].text += run.text
            } else {
                runs.append(run)
            }
        }
        recordings.write(pieces, runs: runs, activeID: activeID, nextID: nextID)
        return true
    }

    /// Whether all of the dictation is on disk; tried a second time from
    /// memory when something did not get there.
    private func isOnDisk() -> Bool {
        guard let recordings else { return false }
        guard saveToDisk() else { return false }
        if recordings.isSafe { return true }
        recordings.rewrite()
        if saveToDisk(), recordings.isSafe { return true }
        Log.note("recording could not be saved to disk")
        return false
    }

    /// satz is quitting: what is on the card is offered at the next start.
    func quitting() {
        saveToDisk()
        recordings?.flush()
    }

    // MARK: - Segments

    private func newSegment(at location: Int) -> Int {
        var location = wordEdge(near: min(max(0, location), text.length))
        // Never inside another placeholder: right after it instead.
        if let marker = markerContaining(location) { location = NSMaxRange(marker) }
        // A new spot inside another recording's text splits it, so that text
        // stops being replaceable as a whole.
        for id in segments.keys where isStrictlyInside(location, segment: id) {
            freeze(id)
        }
        let id = nextID
        nextID += 1
        segments[id] = Segment()
        let marker = Self.marker(for: id)
        edit { text.insert(marker, at: location) }
        moveCaret(replacing: NSRange(location: location, length: 0), with: marker.length)
        return id
    }

    /// The user edited this recording's text by hand, so a fresh transcript
    /// can no longer replace it. Its text becomes plain text; only the audio
    /// not yet transcribed is still sent, and lands at the placeholder.
    private func freeze(_ id: Int) {
        guard var segment = segments[id] else { return }
        if let range = segmentRange(id) {
            edit { text.removeAttribute(.satzSegment, range: range) }
        }
        segment.audio = Array(segment.audio.dropFirst(segment.transcribed))
        segment.transcribed = 0
        segment.take += 1
        segment.heard = HeardPieces()
        segments[id] = segment
        if sends[id] != nil {
            sends[id]?.cancel()
            sends[id] = nil
            sendCovers[id] = nil
            pieces[id] = nil
            inFlight.remove(id)
            if !(id == activeID && phase == .listening) { send(id) }
        }
    }

    private func append(_ samples: [Float], to id: Int) {
        guard !samples.isEmpty, segments[id] != nil else { return }
        segments[id]?.audio.append(contentsOf: samples)
    }

    private func removeMarkerIfDone(_ id: Int) {
        guard id != activeID, !tailing.contains(id), let segment = segments[id], segment.audio.count == segment.transcribed,
              let marker = markerRange(id) else { return }
        edit { text.deleteCharacters(in: marker) }
        moveCaret(replacing: marker, with: 0)
    }

    /// Keeps where the user put the caret on the same spot in the text while
    /// satz changes the text around it. Text arriving before it pushes it
    /// along; a click right after a pause, before the words came in, ended up
    /// in the middle of them.
    private func moveCaret(replacing range: NSRange, with length: Int) {
        guard let caret else { return }
        if caret >= NSMaxRange(range) {
            self.caret = caret + length - range.length
        } else if caret > range.location {
            // A click inside text that is being replaced stays where it was:
            // moved to the end, it landed on the recording's own placeholder
            // and the next words went there instead of to the click.
            self.caret = min(caret, range.location + length)
        }
    }

    // MARK: - Text queries

    /// A click lands between two letters as easily as between two words, and
    /// speech put there split the word: "Schrei … b". The nearer end of the
    /// word instead.
    private func wordEdge(near location: Int) -> Int {
        let string = text.string as NSString
        func isWordCharacter(_ index: Int) -> Bool {
            guard index >= 0, index < string.length, let scalar = Unicode.Scalar(string.character(at: index)) else { return false }
            return CharacterSet.alphanumerics.contains(scalar)
        }
        guard isWordCharacter(location - 1), isWordCharacter(location) else { return location }
        var start = location
        while isWordCharacter(start - 1) { start -= 1 }
        var end = location
        while isWordCharacter(end) { end += 1 }
        return location - start <= end - location ? start : end
    }

    /// The placeholder where the next words will go, for the card to keep in view.
    var activeMarkerRange: NSRange? {
        activeID.flatMap(markerRange)
    }

    private func markerRange(_ id: Int) -> NSRange? {
        var found: NSRange?
        text.enumerateAttribute(.satzMarker, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value as? Int == id else { return }
            found = found.map { NSUnionRange($0, range) } ?? range
        }
        return found
    }

    /// The placeholder `location` falls strictly inside, if any.
    private func markerContaining(_ location: Int) -> NSRange? {
        guard location > 0, location < text.length,
              let id = text.attribute(.satzMarker, at: location, effectiveRange: nil) as? Int,
              let marker = markerRange(id), location > marker.location else { return nil }
        return marker
    }

    private func isInsideMarker(_ location: Int) -> Bool {
        markerContaining(location) != nil
    }

    private func segmentRange(_ id: Int) -> NSRange? {
        var found: NSRange?
        text.enumerateAttribute(.satzSegment, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            guard value as? Int == id else { return }
            found = found.map { NSUnionRange($0, range) } ?? range
        }
        return found
    }

    private func isAtMarker(_ location: Int, of id: Int) -> Bool {
        guard let marker = markerRange(id) else { return false }
        return location >= marker.location && location <= NSMaxRange(marker)
    }

    private func isStrictlyInside(_ location: Int, segment id: Int) -> Bool {
        guard let range = segmentRange(id) else { return false }
        return location > range.location && location < NSMaxRange(range)
    }

    /// Whether an edit at `range` changes this recording's text or lands
    /// between that text and its placeholder.
    private func touches(_ range: NSRange, segment id: Int) -> Bool {
        guard let textRange = segmentRange(id) else { return false }
        var region = textRange
        if let marker = markerRange(id) { region = NSUnionRange(region, marker) }
        if range.length > 0 {
            return NSIntersectionRange(range, textRange).length > 0
        }
        return range.location > region.location && range.location < NSMaxRange(region)
    }

    private func containsMarker(_ range: NSRange) -> Bool {
        guard range.length > 0 else { return false }
        var found = false
        text.enumerateAttribute(.satzMarker, in: range) { value, _, stop in
            if value != nil {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    /// The text as it will be pasted: everything but the placeholders.
    func plainText() -> String {
        var output = ""
        text.enumerateAttribute(.satzMarker, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            if value == nil { output += (text.string as NSString).substring(with: range) }
        }
        return output
    }

    // MARK: - Housekeeping

    private func edit(_ change: () -> Void) {
        isEditing = true
        text.beginEditing()
        change()
        text.endEditing()
        isEditing = false
        textVersion += 1
        satzEdits += 1
    }

    private func push(_ level: Float) {
        guard phase == .listening else { return }
        levels.removeFirst()
        levels.append(level)
    }

    private func stopEverything() {
        sessionToken += 1
        isCleaning = false
        startToken += 1
        recorder?.cancel()
        recorder = nil
        for task in sends.values { task.cancel() }
        sends = [:]
        sendCovers = [:]
        pieces = [:]
        inFlight = []
        tails = []
        tailing = []
        stopping = []
        finishing?.cancel()
        finishing = nil
        releaseEscape()
        levels = Array(repeating: 0, count: levels.count)
    }

    private func reset() {
        pendingDelivery = nil
        recoveryText = nil
        startWhenDone = false
        transcriptionFailed = false
        microphoneLost = false
        cameFromDisk = false
        justSaved = nil
        edit { text.setAttributedString(NSAttributedString()) }
        segments = [:]
        activeID = nil
        caret = nil
        liveStart = 0
    }

    private func close() {
        closingLater?.cancel()
        stopEverything()
        reset()
        // Whatever was not said to be out or thrown away stays, in the list.
        recordings?.release()
        origin = nil
        originWindow = nil
        originField = nil
        phase = .idle
        onClose()
    }

    private func closeLater(after delay: Duration) {
        closingLater?.cancel()
        let shown = phase
        closingLater = Task {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, phase == shown else { return }
            // An answer that arrived meanwhile stays on the card.
            if case .failed = phase, hasWork { return }
            // A discarded text stays in the menu bar under "Zuletzt verworfen".
            close()
        }
    }

    // MARK: - Escape

    private func holdEscape() {
        guard takesEscape, escape == nil else { return }
        // With satz's menu open, Escape closes the menu, as everywhere else.
        escape = try? HotKey(.escape, onPress: { [weak self] in
            if self?.menuIsOpen() == true { self?.closeMenu() } else { self?.discard() }
        })
    }

    private func releaseEscape() {
        escape = nil
    }

    // MARK: - Fixtures

    /// Puts the card into a fixed state, for snapshots.
    func stage(_ phase: Phase, text staged: String = "", marker: Bool = false, levels levelValues: [Float] = [], cleaning: Bool = false,
               microphoneLost lost: Bool = false) {
        isCleaning = cleaning
        microphoneLost = lost
        edit {
            text.setAttributedString(NSAttributedString(string: staged, attributes: Self.textAttributes))
            if marker { text.append(Self.marker(for: 1)) }
        }
        self.phase = phase
        guard !levelValues.isEmpty else { return }
        for index in levels.indices {
            levels[index] = levelValues[index % levelValues.count]
        }
    }

    /// After another colour family is picked: the text already in the card
    /// takes the new colours too.
    func recolor() {
        let all = NSRange(location: 0, length: text.length)
        isEditing = true
        text.beginEditing()
        text.addAttribute(.foregroundColor, value: NSColor(Theme.dark.ink), range: all)
        text.enumerateAttribute(.satzMarker, in: all) { value, range, _ in
            if value != nil { text.addAttribute(.foregroundColor, value: NSColor(Theme.dark.accent), range: range) }
        }
        text.endEditing()
        isEditing = false
        textVersion += 1
    }

    // MARK: - Styling

    /// The card's text: Source Sans on petrol, the same in light and dark mode.
    static var textAttributes: [NSAttributedString.Key: Any] {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineHeightMultiple = 1.1
        return [
            .font: NSFont(name: "SourceSans3-Roman_Regular", size: 14) ?? .systemFont(ofSize: 14),
            .foregroundColor: NSColor(Theme.dark.ink),
            .paragraphStyle: paragraph,
        ]
    }

    static func marker(for id: Int) -> NSAttributedString {
        var attributes = textAttributes
        attributes[.foregroundColor] = NSColor(Theme.dark.accent)
        attributes[.satzMarker] = id
        // With a space of its own, so it never sticks to the text before it.
        return NSAttributedString(string: " …", attributes: attributes)
    }

    /// The app the user is working in, never satz itself.
    static func frontmostOtherApp() -> NSRunningApplication? {
        let front = NSWorkspace.shared.frontmostApplication
        return front?.bundleIdentifier == Bundle.main.bundleIdentifier ? nil : front
    }
}

extension Transcriber.Failure {
    /// Two or three words, for the card and the menu.
    var short: String {
        switch self {
        case .noKey: de("Kein Schlüssel", en: "No key")
        case .unauthorized: de("Schlüssel abgelehnt", en: "Key rejected")
        case .keyOrRegionWrong: de("Schlüssel oder Region falsch", en: "Key or region wrong")
        case .rateLimited: de("Anbieter drosselt", en: "Provider busy")
        case .offline: de("Keine Verbindung", en: "No connection")
        case .timedOut: de("Zeitüberschreitung", en: "Timed out")
        // With the status: a wrong model (404) and a server fault (500) read alike.
        case .server(let status, _) where status > 0: de("Fehler beim Anbieter (\(status))", en: "Provider error (\(status))")
        case .server: de("Fehler beim Anbieter", en: "Provider error")
        // The address sent us elsewhere and satz did not follow: the reason is
        // the address, said as such. The long version is in the log.
        case .redirected: de("Adresse leitet um", en: "Address redirects")
        case .unreadableResponse: de("Antwort unlesbar", en: "Unreadable answer")
        case .tooLarge: de("Zu lang für den Anbieter", en: "Too long for the provider")
        case .noCredit: de("Kein Guthaben beim Anbieter", en: "No credit left")
        case .partMissing: de("Ein Teil fehlt", en: "Part is missing")
        }
    }
}
