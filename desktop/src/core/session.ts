import { de } from './language'
import { Doc, type Range, type Run } from './doc'
import { HeardPieces } from './longRecording'
import { applyReplacements, type Replacement } from './replacements'
import { hasSpeech } from './speech'
import { fit } from './textFitting'
import { TranscriptionFailure } from './transcriber'
import { historyIssueText, type HistoryPersistenceIssue } from './history'

/**
 * One dictation, from the shortcut to the paste. A port of the Mac app's
 * Session.swift, including its fixes: audio still in the microphone survives a
 * discard, the caret follows satz's own edits, a quick hold-mode tap after a
 * pause keeps the text, the tail of a pause never doubles audio, speech never
 * lands inside a word.
 *
 * Audio is not cut as long as the provider takes it whole (longRecording.ts has
 * the one exception): each insertion spot is one recording, a pause sends the
 * recording so far, and finishing sends the whole of it again.
 */
export type Phase =
  | { kind: 'idle' }
  | { kind: 'starting' }
  | { kind: 'listening' }
  /** `lost`: the microphone went away while listening ("Mikrofon getrennt"); what it recorded is kept. */
  | { kind: 'paused'; lost?: boolean }
  /** `cleaning`: the text is with the cleanup model ("Räumt auf"). */
  | { kind: 'finishing'; cleaning?: boolean }
  /** `canRestore`: the text is kept as a snapshot and the card can bring it back (a delivery that threw). */
  | { kind: 'failed'; message: string; canRetry: boolean; canRestore?: boolean }
  | { kind: 'discarded' }
  /** Closed before there was a text: the recording is on disk, and the tray and the history offer it again. Undo for a moment. */
  | { kind: 'saved' }
  | { kind: 'clipboard' }
  /** Pasted as it was said: the cleanup failed (the reason is in the history and the log). */
  | { kind: 'notCleaned'; reason: string }

/** What a dictation's cleanup did, for the history: the text before it, and "ok" or why it failed. */
export interface CleanupOutcome { original: string; outcome: string }

/** What records: the microphone, or a file in test mode. */
export interface AudioSource {
  start(): Promise<void>
  readonly sampleCount: number
  samples(from: number, to: number): Float32Array
  /** Stops after a short tail that keeps the last word; everything since start. */
  finishSamples(): Promise<Float32Array | null>
  cancel(): void
  onLevel?: (level: number) => void
  /**
   * The microphone went away by itself (unplugged, the audio system failed).
   * The source ends where it did: sampleCount stops there, and finishSamples
   * returns everything up to it.
   */
  onLost?: () => void
}

/** The card's text and which audio belongs where in it, as it is on disk beside the audio (main/recordings.ts). */
export interface Draft {
  started: string
  runs: Run[]
  segments: { id: number; file: string; transcribed: number }[]
  activeID: number | null
  nextID: number
  /** Why there is no text yet, in the words the card used. */
  failure?: string
  /** The user closed it before there was a text: kept like the others, but nothing that waits for them. */
  closed?: boolean
}
export interface SavedRecording { id: string; draft: Draft; seconds: number }
export interface LoadedRecording { id: string; draft: Draft; audio: Map<number, Float32Array> }
/** Audio of one spot in the text: what is settled and what is still in a microphone, as one stretch that only grows at its end. */
export interface RecordingPiece {
  id: number
  /** Which file: a new one when the start of the audio was dropped. */
  take: number
  transcribed: number
  count: number
  read(from: number, to: number): Float32Array
}
/** The dictations whose text is not out yet, as files (main/recordings.ts). */
export interface Recordings {
  readonly isWriting: boolean
  /** The one on the card. */
  readonly currentID: string | null
  /** The one on the card failed once, or came from the list: it stays until its text is out. */
  readonly isKept: boolean
  readonly isSafe: boolean
  begin(): void
  resume(loaded: LoadedRecording): void
  write(pieces: RecordingPiece[], runs: Run[], activeID: number | null, nextID: number): void
  rewrite(): void
  keep(failure: string): void
  close(reason: string): void
  release(): void
  takeBack(id: string): boolean
  forget(): void
  handOver(): { id: string | null; delivered(): void; failed(): void }
  load(id: string): LoadedRecording | null
  remove(id: string): void
}

export interface SessionDeps {
  makeSource(): AudioSource
  /**
   * The transcript of 16 kHz mono samples. Throws TranscriptionFailure.
   * `signal` aborts once nobody waits for the answer (thrown away, or the
   * recording grew and went again): the upload, its retries and the local
   * pieces still to decode stop there. `heard` is what earlier tries at this
   * recording brought back, and `progress` the pieces of a long one that are.
   */
  transcribe(samples: Float32Array, signal: AbortSignal, heard: HeardPieces, progress: (done: number, of: number) => void): Promise<string>
  /** Where dictations are written down until their text is out. */
  recordings?: Recordings
  replacements(): Replacement[]
  /** What keeps the provider from working, in two or three words: no key,
   *  or a local model not downloaded yet. null when it is ready. */
  missing(): string | null
  endpointMissing(): boolean
  triggerMode(): 'tap' | 'hold'
  /** Pastes; false with a reason when the text only reached the clipboard. `cleanup` when cleanup was on. */
  deliver(text: string, cleanup?: CleanupOutcome): Promise<{ pasted: boolean; reason?: string; historyIssue?: HistoryPersistenceIssue }>
  /** Cleanup is on: the text goes to the cleanup model before it is pasted. */
  cleansText?(): boolean
  /**
   * The cleaned text, or the original with the reason it stayed so ('ok'
   * otherwise). Never throws. `signal` aborts once nobody waits for the
   * answer (thrown away, or another dictation began): the request stops, and
   * a late answer neither costs more nor counts as a measurement.
   */
  cleanup?(text: string, signal: AbortSignal): Promise<{ text: string; outcome: 'ok' | string }>
  log?(message: string): void
  /** Sample rate of everything the sources produce. */
  sampleRate?: number
  /** Whether a recording has speech in it; core/speech.ts's gate unless a test (audio made of letters) gives its own. */
  hasSpeech?(samples: Float32Array): boolean
}

/** `futile`: asking again with this audio fails the same way (the provider's upload limit), so no Retry. */
interface Segment {
  audio: Float32Array; transcribed: number; failure?: string; futile?: boolean
  /** Counts how often the start of `audio` was dropped (`freeze`), for the file it is written to. */
  take: number
  heard: HeardPieces
}
interface Held { id: number; source: AudioSource; start: number; end?: number }

export interface Snapshot {
  doc: Doc
  segments: Map<number, Segment>
  activeID: number | null
  nextID: number
  preview: string
  /** Its files, when it was to be pasted and that failed: they go once it is written anew. */
  recording?: string | null
}

/** How much talking a crash can cost, in milliseconds. */
const WRITES_EVERY = 5000

const concat = (a: Float32Array, b: Float32Array) => {
  if (b.length === 0) return a
  const out = new Float32Array(a.length + b.length)
  out.set(a); out.set(b, a.length)
  return out
}

export const MARKER = ' …'

const blank = (): Segment => ({ audio: new Float32Array(0), transcribed: 0, take: 0, heard: new HeardPieces() })

export class Session {
  phase: Phase = { kind: 'idle' }
  /** Enough history to fill the full card's waveform; the pill shows the end. */
  levels: number[] = new Array(32).fill(0)
  readonly doc = new Doc()
  /** The last dictation thrown away, for Rückgängig and the tray's restore. */
  discarded: Snapshot | null = null
  /** The dictation `discarded` came from (`generation`). */
  private discardedGeneration = 0
  /**
   * A second text to bring back, next in line once `discarded` is taken: a
   * paste that failed while a newer dictation held that place. Either one
   * written over the other was lost.
   */
  private behind: { snapshot: Snapshot; generation: number } | null = null

  onChange: () => void = () => {}
  onOpen: () => void = () => {}
  /** The microphone starts: a new dictation, or more after a pause. The card
   *  also opens for messages, which are not a reason to pause the music. */
  onRecord: () => void = () => {}
  /** A dictation begins, or a discarded one is restored from the tray: note its destination now. */
  onBegin: () => void = () => {}
  onClose: () => void = () => {}

  private segments = new Map<number, Segment>()
  private activeID: number | null = null
  private nextID = 1
  private source: AudioSource | null = null
  private liveStart = 0
  private caret: number | null = null
  private sends = new Map<number, { promise: Promise<void>; covers: number; gen: number; controller: AbortController }>()
  private sendGen = 0
  private tailing = new Set<number>()
  private tails: Promise<void>[] = []
  /** The cleanup under way, stopped with everything else. */
  private cleaning: AbortController | null = null
  private stopping: Held[] = []
  private sessionToken = 0
  private startToken = 0
  /**
   * Counts the dictations begun (and restored): a queued start belongs to the
   * delivery that read it and is dropped when another dictation began since.
   */
  private generation = 0
  /** The shortcut was pressed to finish while the microphone was still opening. */
  private finishWhenOpen = false
  /** The shortcut was pressed while the last dictation was being written. */
  private startWhenDone = false
  private transcriptionFailed = false
  /** The card was opened for a saved recording. */
  private cameFromDisk = false
  /** What Undo brings back while the card says "Aufnahme gesichert". */
  private justSaved: { snapshot: Snapshot; id: string } | null = null
  /** Pieces of long recordings that are back, and how many there are. */
  private pieces = new Map<number, { done: number; of: number }>()
  private writeTimer: ReturnType<typeof setInterval> | null = null
  /** The shortcut is down now (hold to talk): a queued start waits for it. */
  private keyHeld = false
  private closeTimer: ReturnType<typeof setTimeout> | null = null
  private breathTimer: ReturnType<typeof setInterval> | null = null
  breathBright = true

  constructor(readonly deps: SessionDeps) {}

  private get rate() { return this.deps.sampleRate ?? 16_000 }
  private hears(samples: Float32Array) { return this.deps.hasSpeech ? this.deps.hasSpeech(samples) : hasSpeech(samples, this.rate) }
  private changed() { this.onChange() }
  private log(message: string) { this.deps.log?.(message) }

  // MARK: - State for the card

  get hasRealText() { return this.doc.plain().trim() !== '' }
  /** Anything a closing card would throw away: text, audio, a microphone in its tail, an answer on its way. */
  private get hasWork() {
    return this.hasRealText || [...this.segments.values()].some(s => s.audio.length > 0) || this.stopping.length > 0 || this.sends.size > 0
  }
  get inFlight() { return this.sends.size }
  /** "2/4" while a recording is on its way in pieces: half an hour takes a minute or two, and should not look stuck. */
  get progress(): string | null {
    const long = [...this.pieces.values()].filter(p => p.of > 1)
    return long.length === 0 ? null : `${long.reduce((n, p) => n + p.done, 0)}/${long.reduce((n, p) => n + p.of, 0)}`
  }
  /** The card was opened for a saved recording, and its text is on the way. */
  get isWritingSaved() { return this.phase.kind === 'paused' && this.cameFromDisk && this.sends.size > 0 }
  get editingSession() { return this.generation }
  /** A paused transcript is final only after its microphone tail and requests finish. */
  get canEdit() {
    return this.phase.kind === 'paused' && this.tailing.size === 0 && this.sends.size === 0 &&
      [...this.segments.values()].every(s => s.audio.length === s.transcribed && !s.failure)
  }
  get canRestore() {
    const p = this.phase
    return ['idle', 'discarded', 'saved', 'clipboard', 'notCleaned'].includes(p.kind) || (p.kind === 'failed' && p.canRestore === true)
  }
  plainText() { return this.doc.plain() }

  // MARK: - Shortcut

  /** The shortcut went down. */
  press() {
    this.keyHeld = true
    const mode = this.deps.triggerMode(), p = this.phase
    if (p.kind === 'idle' || p.kind === 'discarded' || p.kind === 'saved' || p.kind === 'clipboard' || p.kind === 'notCleaned') return this.begin()
    if (mode === 'tap' && (p.kind === 'listening' || p.kind === 'paused')) return this.finish()
    // Pressed again while the microphone is still opening (a slow Bluetooth
    // headset): kept, and done once it is open. Ignored, it ran on.
    if (mode === 'tap' && p.kind === 'starting') { this.finishWhenOpen = true; return }
    if (p.kind === 'failed') {
      // Retry sends the same audio. The shortcut starts a fresh recording,
      // with the failed one kept on disk (or, where that failed, discarded).
      if (p.canRetry && this.transcriptionFailed) {
        this.discard()
        return this.begin()
      }
      // Nothing kept to send ("Kein Schlüssel", "Nichts gehört"): start over.
      // Text on the card counts: starting over wiped it after a microphone
      // failed on resume.
      if (p.canRetry || this.hasWork) return this.finish()
      return this.begin()
    }
    // The next dictation, started while this one is still being written: it
    // begins once this one is out. Ignored, the words said meanwhile were lost.
    // Holding to talk, the key is down when it is asked for, and release()
    // takes it back if the key comes up before this dictation is out.
    if (p.kind === 'finishing') { this.startWhenDone = mode === 'hold' ? true : !this.startWhenDone; return }
    if (mode === 'hold' && p.kind === 'paused') return this.resume()
  }

  /**
   * "satz --toggle" from a desktop shortcut (Wayland, or no keyboard hook):
   * start and finish like a tap, whatever the trigger mode. In hold mode a
   * press never finished, and the dictation could only be thrown away.
   */
  toggle() {
    const p = this.phase.kind
    if (p === 'listening' || p === 'paused') return this.finish()
    if (p === 'starting') { this.finishWhenOpen = true; return }
    if (p === 'finishing') { this.startWhenDone = !this.startWhenDone; return }
    if (p === 'failed') return this.press()
    this.begin()
  }

  /** The shortcut came up. Only meaningful while holding to talk. */
  release() {
    this.keyHeld = false
    if (this.deps.triggerMode() !== 'hold') return
    if (this.phase.kind === 'listening') return this.finish()
    // Let go before the last dictation was out: there is nothing to hold for,
    // and a recording started now would run on with the key up.
    if (this.phase.kind === 'finishing') { this.startWhenDone = false; return }
    if (this.phase.kind === 'starting') {
      // Let go before the microphone opened. Earlier text stays, paused.
      if (this.hasRealText || [...this.segments.values()].some(s => s.audio.length > 0) || this.stopping.length > 0) {
        this.startToken++
        this.phase = { kind: 'paused' }
        this.changed()
      } else {
        this.close()
      }
    }
  }

  // MARK: - Card buttons

  toggleMicrophone() {
    if (this.phase.kind === 'listening') this.pause()
    else if (this.phase.kind === 'paused') this.resume()
  }

  /**
   * × and Escape. What has no text yet is kept as a recording, whatever its
   * length; a text the user does not want is recoverable for a while: see
   * undoDiscard and restore.
   */
  discard() {
    const p = this.phase.kind
    if (p === 'idle') return
    if (p === 'discarded' || p === 'saved' || p === 'clipboard' || p === 'notCleaned') return this.close()
    // What was said is kept too, also the part still in the microphone.
    const kept = new Map<number, Segment>()
    for (const [id, s] of this.segments) kept.set(id, { audio: s.audio, transcribed: s.transcribed, take: s.take, heard: s.heard })
    const held = [...this.stopping]
    if (this.source && this.activeID) held.push({ id: this.activeID, source: this.source, start: this.liveStart })
    for (const piece of held) {
      const segment = kept.get(piece.id)
      if (segment) segment.audio = concat(segment.audio, piece.source.samples(piece.start, piece.end ?? piece.source.sampleCount))
    }
    const snapshot: Snapshot = { doc: this.doc.clone(), segments: kept, activeID: this.activeID, nextID: this.nextID, preview: this.doc.plain() }
    // Closing the card does not throw away what has no text yet. It went into
    // memory, until the next one: half an hour of talking was lost that way,
    // to a provider that refused it or to one Escape too many.
    const recordings = this.deps.recordings, id = recordings?.currentID
    const isUnwritten = [...kept.values()].some(s => s.audio.length > s.transcribed) && !this.isSlip([...kept.values()].map(s => s.audio))
    if (recordings && id && (recordings.isKept || isUnwritten)) {
      recordings.close(de('Verworfen', 'Discarded'))
      if (this.isOnDisk()) {
        this.log(`closed while ${p}, the recording is kept`)
        this.stopEverything()
        this.reset()
        recordings.release()
        this.justSaved = { snapshot, id }
        this.phase = { kind: 'saved' }
        this.changed()
        this.closeLater(5000)
        return
      }
    }
    this.log(`discarded while ${p}`)
    this.stopEverything()
    this.reset()
    // What could not be saved whole is still better than nothing.
    if (this.deps.recordings?.isKept) this.deps.recordings.release()
    else this.deps.recordings?.forget()
    const hasContent = snapshot.preview.trim() !== '' || [...kept.values()].some(s => s.audio.length > 0)
    if (!hasContent) return this.close()
    this.keepDiscarded(snapshot, this.generation)
    this.phase = { kind: 'discarded' }
    this.changed()
    this.closeLater(5000)
  }

  /** The shortcut hit by mistake: under two seconds, and nothing said. */
  private isSlip(audio: Float32Array[]) {
    return audio.reduce((n, a) => n + a.length, 0) < 2 * this.rate && !audio.some(a => this.hears(a))
  }

  /** "Rückgängig", while the card says "Verworfen" or "Aufnahme gesichert". */
  undoDiscard() {
    if (this.phase.kind === 'saved' && this.justSaved) {
      const { snapshot, id } = this.justSaved
      return this.restore(snapshot, undefined, id)
    }
    if (this.phase.kind !== 'discarded' || !this.discarded) return
    this.restore(this.takeDiscarded())
  }

  /** The tray's restore: only takes the snapshot when it can come back. */
  restoreLast() {
    if (!this.canRestore || !this.discarded) return
    // Restore goes where the user is now, even if a different dictation was
    // completed meanwhile. Immediate Undo above keeps the original target.
    this.onBegin()
    this.restore(this.takeDiscarded())
  }

  private keepDiscarded(snapshot: Snapshot, generation: number) {
    this.discarded = snapshot
    this.discardedGeneration = generation
  }

  /** The snapshot to bring back; the one waiting behind it moves up, for the tray. */
  private takeDiscarded(): Snapshot {
    const snapshot = this.discarded!
    this.discarded = this.behind?.snapshot ?? null
    this.discardedGeneration = this.behind?.generation ?? 0
    this.behind = null
    return snapshot
  }

  /** A recording from the list, back on the card and on its way to the provider in use now. Its text waits there, like a restored one's, for the shortcut: a minute later nobody knows which field it would hit. */
  async open(id: string) {
    const recordings = this.deps.recordings
    if (!recordings || !this.canRestore) return
    const loaded = recordings.load(id)
    if (!loaded) return
    const { draft } = loaded
    const segments = new Map<number, Segment>()
    for (const saved of draft.segments) {
      const audio = loaded.audio.get(saved.id) ?? new Float32Array(0)
      // "Nothing heard" counts as written, and is what the user wants tried again.
      const hasText = draft.runs.some(run => run.seg === saved.id)
      segments.set(saved.id, { audio, transcribed: hasText ? Math.min(Number(saved.transcribed) || 0, audio.length) : 0, take: Number(/-(\d+)\.wav$/.exec(saved.file)?.[1] ?? 0), heard: new HeardPieces() })
    }
    // A spot nothing was said into yet has no file, but the next words go
    // there: without its recording they would be dropped.
    for (const spot of [...draft.runs.map(run => run.mark), draft.activeID ?? 0]) if (spot && !segments.has(spot)) segments.set(spot, blank())
    const doc = Doc.fromRuns(draft.runs)
    this.log(`saved recording opened, ${(draft.segments.reduce((n, s) => n + (loaded.audio.get(s.id)?.length ?? 0), 0) / this.rate).toFixed(1)} s`)
    this.onBegin()
    this.restore({ doc, segments, activeID: draft.activeID, nextID: Math.max(draft.nextID, 1, ...[...segments.keys()].map(key => key + 1)), preview: doc.plain() }, loaded)
    await this.restored
  }

  /** Settled once everything a restored card sent is back. */
  private restored: Promise<void> = Promise.resolve()

  /** Says how it went then. Nobody has pressed anything, so nothing else would: a second failure looked like a pause. */
  private async watchRestored() {
    const token = this.sessionToken
    while (this.sends.size > 0) {
      await [...this.sends.values()][0].promise
      if (token !== this.sessionToken) return
    }
    if (this.phase.kind !== 'paused' || this.stopping.length > 0) return
    if ([...this.segments.values()].some(s => s.failure)) this.fail()
    else if (this.cameFromDisk && !this.hasRealText) this.nothingHeard()
  }

  /**
   * @param recording the one from the list the snapshot was made from.
   * @param saved the one the card has just let go of, for Undo.
   */
  restore(snapshot: Snapshot, recording?: LoadedRecording, saved?: string) {
    if (!this.canRestore) return
    this.generation++
    this.cancelClose()
    this.stopEverything()
    this.reset()
    this.doc.setFrom(snapshot.doc)
    this.segments = new Map(snapshot.segments)
    this.activeID = snapshot.activeID
    this.nextID = snapshot.nextID
    if (this.activeID && !this.doc.rangeOf('mark', this.activeID)) this.activeID = this.newSegment(this.doc.length)
    if (recording) this.deps.recordings?.resume(recording)
    else if (!saved || !this.deps.recordings?.takeBack(saved)) this.deps.recordings?.begin()
    this.cameFromDisk = recording !== undefined
    this.phase = { kind: 'paused' }
    this.onOpen()
    this.breathe()
    this.writeDown()
    if (snapshot.recording && this.isOnDisk()) this.deps.recordings?.remove(snapshot.recording)
    this.changed()
    // Anything that was on its way when it was thrown away goes again.
    for (const [id, s] of this.segments) if (s.audio.length > s.transcribed) this.send(id)
    this.restored = this.watchRestored()
  }

  /** "Nochmal" after a failure. */
  retry() {
    if (this.phase.kind === 'failed' && this.phase.canRetry) this.finish()
  }

  /** Persistence failed after delivery or a history action; never offers to insert the text again. */
  showHistoryWarning(issue: HistoryPersistenceIssue) {
    if (this.phase.kind !== 'idle') return
    this.phase = { kind: 'failed', message: de(historyIssueText(issue, 'de').title, historyIssueText(issue, 'en').title), canRetry: false }
    this.onOpen()
    this.changed()
    this.closeLater(5000)
  }

  // MARK: - Clicks in the text

  editText(generation: number, before: string, text: string, caret: number): boolean {
    if (!this.canEdit || generation !== this.generation || before !== this.doc.plain() ||
        typeof text !== 'string' || !Number.isSafeInteger(caret) || caret < 0 || caret > text.length) return false
    if (before === text) {
      // The editor omits placeholders. A caret-only click must still use
      // Doc's offsets, and keep the recording's context when it is unchanged.
      let plain = 0, physical = 0
      for (const run of this.doc.runs()) {
        if (!run.mark && caret <= plain + run.text.length) {
          this.caret = physical + caret - plain
          this.changed()
          return true
        }
        if (!run.mark) plain += run.text.length
        physical += run.text.length
      }
      this.caret = physical
      this.changed()
      return true
    }
    // All recorded audio has arrived. Keep the correction as plain text, so
    // resuming cannot replace it with a fresh decode of the earlier recording.
    for (const id of this.segments.keys()) this.freeze(id)
    this.doc.replace({ location: 0, length: this.doc.length }, text)
    this.activeID = null
    this.caret = caret
    this.changed()
    return true
  }

  /** A click while listening moves where speech goes; any click counts for after a pause. */
  userMovedCaret(location: number) {
    this.caret = location
    if (this.phase.kind !== 'listening' || !this.source || !this.activeID || this.isAtMarker(location, this.activeID)) return
    const id = this.activeID
    const end = this.source.sampleCount
    this.append(this.source.samples(this.liveStart, end), id)
    this.liveStart = end
    this.activeID = this.newSegment(location)
    this.caret = null
    this.send(id)
    this.removeMarkerIfDone(id)
    this.changed()
  }

  // MARK: - Steps

  private begin() {
    this.generation++
    this.cancelClose()
    this.stopEverything()
    this.reset()
    // Checked before recording: finding out once you have finished speaking
    // loses the whole message.
    const missing = this.deps.missing()
    if (missing) {
      this.phase = { kind: 'failed', message: missing, canRetry: false }
      this.onOpen(); this.changed(); this.closeLater(5000)
      return
    }
    if (this.deps.endpointMissing()) {
      this.phase = { kind: 'failed', message: de('Adresse fehlt', 'Address missing'), canRetry: false }
      this.onOpen(); this.changed(); this.closeLater(5000)
      return
    }
    this.activeID = this.newSegment(0)
    this.log('dictation started')
    this.deps.recordings?.begin()
    this.onBegin()
    this.onOpen()
    this.breathe()
    this.writeDown()
    this.startRecording()
  }

  private startRecording() {
    const mine = ++this.startToken
    this.finishWhenOpen = false
    this.phase = { kind: 'starting' }
    this.onRecord()
    this.levels = this.levels.map(() => 0)
    this.changed()
    const source = this.deps.makeSource()
    source.onLevel = level => this.push(level)
    source.onLost = () => this.lost(source)
    source.start().then(() => {
      // Thrown away while starting: close the microphone that just opened.
      if (mine !== this.startToken || this.phase.kind !== 'starting') { source.cancel(); return }
      this.source = source
      this.liveStart = 0
      // A microphone still in its tail from a pause stops counting here.
      for (const held of this.stopping) if (held.end === undefined) held.end = held.source.sampleCount
      this.phase = { kind: 'listening' }
      this.changed()
      if (this.finishWhenOpen) { this.finishWhenOpen = false; this.finish() }
    }, error => {
      if (mine !== this.startToken) return
      this.phase = { kind: 'failed', message: String((error as Error)?.message ?? error), canRetry: false }
      // Anything worth keeping stays for the shortcut or ×; an answer still
      // on its way arrives on it.
      if (!this.hasWork) this.closeLater(5000)
      this.changed()
    })
  }

  /** `lost`: the microphone went away, and the card says so. */
  private pause(lost = false) {
    const source = this.source, id = this.activeID
    if (this.phase.kind !== 'listening' || !source || !id) return
    this.source = null
    this.phase = lost ? { kind: 'paused', lost: true } : { kind: 'paused' }
    this.levels = this.levels.map(() => 0)
    const start = this.liveStart, token = this.sessionToken
    this.tailing.add(id)
    const held: Held = { id, source, start }
    this.stopping.push(held)
    this.changed()
    this.tails.push((async () => {
      const samples = (await source.finishSamples()) ?? new Float32Array(0)
      if (token !== this.sessionToken) return
      const end = Math.min(held.end ?? samples.length, samples.length)
      this.stopping = this.stopping.filter(h => h !== held)
      this.tailing.delete(id)
      this.append(samples.subarray(Math.min(start, end), end), id)
      this.send(id)
      this.removeMarkerIfDone(id)
      this.changed()
    })())
  }

  /**
   * The microphone went away while recording. Listening on, the card showed a
   * recording that heard nothing, and finishing sent only the words from
   * before without a word about the rest. Now the dictation pauses with what
   * was recorded and says so: Weitersprechen opens the microphone there is
   * now, finishing sends what there is. In a pause's tail the recording just
   * ends there, and the paused card says why.
   */
  private lost(source: AudioSource) {
    if (source === this.source && this.phase.kind === 'listening') {
      this.log('microphone lost while listening')
      return this.pause(true)
    }
    if (this.phase.kind === 'paused' && !this.phase.lost && this.stopping.some(held => held.source === source)) {
      this.log('microphone lost in a pause')
      this.phase = { kind: 'paused', lost: true }
      this.changed()
    }
  }

  private resume() {
    if (this.phase.kind !== 'paused') return
    if (this.caret !== null && this.activeID && !this.isAtMarker(this.caret, this.activeID)) {
      const old = this.activeID
      this.activeID = this.newSegment(this.caret)
      this.removeMarkerIfDone(old)
    } else if (!this.activeID || !this.doc.rangeOf('mark', this.activeID)) {
      this.activeID = this.newSegment(this.caret ?? this.doc.length)
    }
    this.caret = null
    this.startRecording()
  }

  private finish() {
    const p = this.phase.kind
    if (p !== 'listening' && p !== 'paused' && p !== 'failed') return
    // A saved recording was opened from satz's tray or window, minutes ago
    // perhaps: the shortcut says where its text goes.
    if (this.cameFromDisk) this.onBegin()
    this.phase = { kind: 'finishing' }
    this.transcriptionFailed = false
    this.changed()
    const source = this.source, id = this.activeID, start = this.liveStart, pending = this.tails, token = this.sessionToken
    this.source = null
    this.tails = []
    const held: Held | null = source && id ? { id, source, start } : null
    if (held) this.stopping.push(held)
    ;(async () => {
      for (const tail of pending) await tail
      if (held && source && id) {
        const samples = (await source.finishSamples()) ?? new Float32Array(0)
        if (token !== this.sessionToken) return
        this.stopping = this.stopping.filter(h => h !== held)
        this.append(samples.subarray(Math.min(start, samples.length)), id)
      }
      if (token !== this.sessionToken) return
      // All of it on disk before any of it is sent.
      this.saveToDisk()
      for (const [segmentID, s] of this.segments) if (s.audio.length > s.transcribed || s.failure) this.send(segmentID)
      while (this.sends.size > 0) {
        await [...this.sends.values()][0].promise
        if (token !== this.sessionToken) return
      }
      if ([...this.segments.values()].some(s => s.failure)) {
        this.fail()
        // The next dictation was asked for while this one was being written:
        // it starts, and this one waits on disk. It used to be forgotten, and
        // the user talked to a card with an error.
        if (!this.startWhenDone || !this.deps.recordings?.isKept || !this.isOnDisk()) return
        this.discard()
        this.begin()
        return
      }
      await this.deliver()
    })()
  }

  /** Something could not be transcribed. Retry only where the same audio can get through: a recording over the provider's limit never does. */
  private fail() {
    const failed = [...this.segments.values()].filter(s => s.failure)
    this.transcriptionFailed = true
    this.deps.recordings?.keep(failed[0].failure!)
    this.phase = { kind: 'failed', message: failed[0].failure!, canRetry: !failed.some(s => s.futile) }
    this.saveToDisk()
    this.changed()
  }

  private async deliver() {
    // Spaces only: a line break at either end was said ("neue Zeile").
    const output = this.doc.plain().replace(/^ +| +$/g, '')
    const token = this.sessionToken
    // Off, nothing waits: the text goes out as it always did.
    const cleaned = output !== '' && this.deps.cleanup && this.deps.cleansText?.() ? await this.cleanUp(output) : null
    // Thrown away while it was being cleaned up: the late answer is dropped,
    // and so is a start queued before (the shortcut after × is a new one).
    if (token !== this.sessionToken) return
    // Read after the cleanup, which the shortcut may have queued the next
    // dictation behind, and before close() resets it.
    const startNext = this.startWhenDone
    const generation = this.generation
    try {
      await this.deliverText(output, cleaned)
    } finally {
      // The card is gone while the text is pasted, so the next dictation may
      // already have been started by hand; starting the queued one now would
      // cancel its microphone and wipe what was said.
      // Holding to talk, a key let go while the text was pasted (the card
      // already closed, so release() could not take the start back) means
      // no new dictation: it would run on with the key up.
      if (startNext && generation === this.generation && (this.deps.triggerMode() !== 'hold' || this.keyHeld)) this.begin()
    }
  }

  /**
   * The recording stays all the same: the level that counts as speech may be
   * wrong about a quiet microphone. Asked for again from the list, it is sent
   * whatever its level.
   */
  private nothingHeard() {
    const audio = [...this.segments.values()].map(s => s.audio), recordings = this.deps.recordings
    const heard = de('Nichts gehört', 'Nothing heard')
    this.log(`nothing heard in ${(audio.reduce((n, a) => n + a.length, 0) / this.rate).toFixed(1)} s of audio`)
    if (this.isSlip(audio) && !recordings?.isKept) recordings?.forget()
    else {
      recordings?.close(heard)
      this.saveToDisk()
      recordings?.release()
    }
    this.reset()
    this.phase = { kind: 'failed', message: heard, canRetry: false }
    this.changed()
    this.closeLater(3000)
  }

  /**
   * The text through the cleanup model, while the card says "Räumt auf".
   * The card behaves as while writing: × throws it away (and keeps the text
   * restorable), the shortcut queues the next dictation.
   */
  private async cleanUp(output: string): Promise<{ text: string; cleanup: CleanupOutcome }> {
    this.phase = { kind: 'finishing', cleaning: true }
    this.changed()
    let result: { text: string; outcome: string }
    const controller = new AbortController()
    this.cleaning = controller
    try {
      result = await this.deps.cleanup!(output, controller.signal)
    } catch (error) {
      // Never lose the words: whatever went wrong, the original goes out.
      // Called off here (thrown away): no failure to tell of.
      if (!controller.signal.aborted) this.log(`cleanup failed: ${(error as Error)?.name ?? 'error'}`)
      result = { text: output, outcome: de('Anbieter-Fehler', 'Provider error') }
    } finally {
      if (this.cleaning === controller) this.cleaning = null
    }
    const text = result.outcome === 'ok' && result.text.trim() !== '' ? result.text : output
    return { text, cleanup: { original: output, outcome: result.outcome } }
  }

  private async deliverText(output: string, cleaned: { text: string; cleanup: CleanupOutcome } | null) {
    const generation = this.generation
    if (output === '') {
      this.nothingHeard()
      return
    }
    // Kept until it is out: a clipboard that refused the text lost the dictation.
    const snapshot: Snapshot = { doc: this.doc.clone(), segments: new Map(this.segments), activeID: this.activeID, nextID: this.nextID, preview: output }
    this.saveToDisk()
    const files = this.deps.recordings?.handOver()
    snapshot.recording = files?.id
    // Gone before pasting, so the keyboard is back with the app it belongs to.
    this.close()
    let outcome: { pasted: boolean; reason?: string; historyIssue?: HistoryPersistenceIssue }
    try {
      outcome = cleaned ? await this.deps.deliver(cleaned.text, cleaned.cleanup) : await this.deps.deliver(output)
      files?.delivered()
    } catch (error) {
      files?.failed()
      this.log(`delivery failed: ${(error as Error)?.message ?? error}`)
      // A dictation begun and thrown away while this one was being pasted
      // keeps its place: Rückgängig on the card is for it. Written over, Undo
      // brought back this older text instead and the newer one was gone.
      const newer = this.discarded !== null && this.discardedGeneration > generation
      if (this.phase.kind !== 'idle') {
        if (newer) this.behind = { snapshot, generation }
        else this.keepDiscarded(snapshot, generation)
        return
      }
      // The card shows this failure and its restore button, which brings back
      // `discarded`: this text goes in front, the newer one waits behind it.
      if (newer) this.behind = { snapshot: this.discarded!, generation: this.discardedGeneration }
      this.keepDiscarded(snapshot, generation)
      // The text is safe in `discarded`: the card offers it back right here
      // (the tray's entry is there too), and closes like every other failure.
      this.phase = { kind: 'failed', message: de('Nicht eingefügt', 'Not pasted'), canRetry: false, canRestore: true }
      this.onOpen()
      this.changed()
      this.closeLater(5000)
      return
    }
    if (!outcome.pasted) {
      this.log(outcome.reason ?? 'clipboard only')
      // A new dictation started in the meantime: it stays.
      if (this.phase.kind !== 'idle') return
      // The text waiting on the clipboard matters more than why it was not cleaned up.
      this.phase = { kind: 'clipboard' }
      this.onOpen()
      this.changed()
      this.closeLater(4000)
      return
    }
    if (outcome.historyIssue) {
      this.showHistoryWarning(outcome.historyIssue)
      return
    }
    if (cleaned && cleaned.cleanup.outcome !== 'ok') {
      if (this.phase.kind !== 'idle') return
      this.phase = { kind: 'notCleaned', reason: cleaned.cleanup.outcome }
      this.onOpen()
      this.changed()
      this.closeLater(3000)
    }
  }

  // MARK: - Sending

  private send(id: number) {
    const segment = this.segments.get(id)
    if (!segment || segment.audio.length === 0 || !(segment.audio.length > segment.transcribed || segment.failure)) return
    const running = this.sends.get(id)
    // Already on its way with exactly this audio: let it arrive.
    if (running && running.covers === segment.audio.length && !segment.failure) return
    // Silence goes nowhere: a provider answers it with something made up
    // ("Vielen Dank."), and the room's sound is nobody else's business. It
    // counts as sent and said nothing, so a dictation of only silence ends in
    // "Nichts gehört" without a request.
    // One the user asks for by name from the list goes out all the same.
    if (!this.cameFromDisk && !this.hears(segment.audio)) {
      this.log(`no speech in ${(segment.audio.length / this.rate).toFixed(1)} s of audio, not sent`)
      segment.failure = undefined
      segment.futile = undefined
      this.apply('', id, segment.audio.length)
      this.changed()
      return
    }
    segment.failure = undefined
    segment.futile = undefined
    const audio = segment.audio, covered = audio.length, token = this.sessionToken, gen = ++this.sendGen
    // On its way with less audio: replaced below, its answer would be ignored, so it need not come.
    running?.controller.abort()
    const rules = this.deps.replacements()
    const started = Date.now()
    const controller = new AbortController()
    const promise = (async () => {
      let raw: string | null = null, failure: string | null = null, futile = false
      try {
        raw = await this.deps.transcribe(audio, controller.signal, segment.heard, (done, of) => {
          if (token !== this.sessionToken || this.sends.get(id)?.gen !== gen) return
          this.pieces.set(id, { done, of })
          this.changed()
        })
      } catch (error) {
        failure = error instanceof TranscriptionFailure ? error.short : de('Fehler', 'Error')
        futile = error instanceof TranscriptionFailure && error.kind === 'tooLarge'
        // Called off here (thrown away, or sent again with more audio): no failure to tell of.
        if (!controller.signal.aborted) this.log(`transcription failed: ${(error as Error).message}`)
      }
      if (token !== this.sessionToken || this.sends.get(id)?.gen !== gen) return
      this.sends.delete(id)
      this.pieces.delete(id)
      this.log(`sent ${(covered / this.rate).toFixed(1)} s of audio, answer after ${((Date.now() - started) / 1000).toFixed(1)} s`)
      if (raw !== null) {
        const transcript = applyReplacements(rules, raw)
        // Nothing back for audio with speech in it is a failure, not silence:
        // applied, it wiped this spot's text, and "Nichts gehört" then threw
        // the audio away.
        // A spoken line break can be the entire dictation. A provider
        // returning only whitespace has still failed to transcribe it.
        const spokenBreak = raw.trim() !== '' && /[\r\n]/.test(transcript)
        if (!spokenBreak && transcript.trim() === '' && this.hears(audio)) {
          this.log(`empty answer for ${(covered / this.rate).toFixed(1)} s of speech, kept for another try`)
          const s = this.segments.get(id); if (s) s.failure = de('Nichts verstanden', 'Not understood')
        } else this.apply(transcript, id, covered)
      } else { const s = this.segments.get(id); if (s) { s.failure = failure ?? undefined; s.futile = futile } }
      this.changed()
    })()
    this.sends.set(id, { promise, covers: covered, gen, controller })
    this.changed()
  }

  /** A recording's text goes over its previous text, or at its placeholder. */
  private apply(transcript: string, id: number, count: number) {
    const segment = this.segments.get(id)
    if (!segment) return
    const existing = this.doc.rangeOf('seg', id)
    const marker = this.doc.rangeOf('mark', id)
    const target: Range = existing ?? (marker ? { location: marker.location, length: 0 } : { location: this.doc.length, length: 0 })
    const skip = marker && marker.location === target.location + target.length ? marker.length : 0
    const piece = fit(transcript, this.doc.text(), target, skip)
    this.doc.replace(target, piece, { seg: id })
    this.moveCaret(target, piece.length)
    segment.transcribed = count
    this.removeMarkerIfDone(id)
  }

  // MARK: - Segments

  private newSegment(at: number) {
    let location = this.wordEdge(Math.min(Math.max(0, at), this.doc.length))
    // Never inside another placeholder: right after it instead.
    const inside = this.markerContaining(location)
    if (inside) location = inside.location + inside.length
    // A new spot inside another recording's text splits it.
    for (const id of this.segments.keys()) if (this.isStrictlyInside(location, id)) this.freeze(id)
    const id = this.nextID++
    this.segments.set(id, blank())
    this.doc.insert(location, MARKER, { mark: id })
    this.moveCaret({ location, length: 0 }, MARKER.length)
    return id
  }

  /** Its text becomes plain text; only audio not yet transcribed is still sent. */
  private freeze(id: number) {
    const segment = this.segments.get(id)
    if (!segment) return
    const range = this.doc.rangeOf('seg', id)
    if (range) this.doc.clearSeg(range)
    segment.audio = segment.audio.subarray(segment.transcribed)
    segment.transcribed = 0
    segment.take++
    segment.heard = new HeardPieces()
    if (this.sends.has(id)) {
      this.sends.get(id)!.controller.abort()
      this.sends.delete(id)
      this.pieces.delete(id)
      if (!(id === this.activeID && this.phase.kind === 'listening')) this.send(id)
    }
  }

  private append(samples: Float32Array, id: number) {
    const segment = this.segments.get(id)
    if (samples.length === 0 || !segment) return
    segment.audio = concat(segment.audio, samples)
  }

  private removeMarkerIfDone(id: number) {
    const segment = this.segments.get(id)
    const marker = this.doc.rangeOf('mark', id)
    if (id === this.activeID || this.tailing.has(id) || !segment || segment.audio.length !== segment.transcribed || !marker) return
    this.doc.delete(marker)
    this.moveCaret(marker, 0)
  }

  /** Keeps the user's caret on the same spot while satz changes the text around it. */
  private moveCaret(range: Range, length: number) {
    if (this.caret === null) return
    if (this.caret >= range.location + range.length) this.caret += length - range.length
    // A click inside text being replaced stays where it was: moved to the end,
    // it landed on the recording's own placeholder.
    else if (this.caret > range.location) this.caret = Math.min(this.caret, range.location + length)
  }

  /** A click between two letters goes to the nearer end of the word. */
  private wordEdge(location: number) {
    const text = this.doc.text()
    // By the character each UTF-16 unit belongs to: an accent written as its
    // own mark ("e" + U+0301) and both halves of a letter beyond U+FFFF are
    // part of the word. Read unit by unit they were not, and "Cafe\u0301s"
    // took speech between "é" and "s".
    const word = (i: number) => {
      if (i < 0 || i >= text.length) return false
      const low = /[\uDC00-\uDFFF]/.test(text[i]) && i > 0 && /[\uD800-\uDBFF]/.test(text[i - 1])
      return /[\p{L}\p{N}\p{M}]/u.test(String.fromCodePoint(text.codePointAt(low ? i - 1 : i)!))
    }
    if (!word(location - 1) || !word(location)) return location
    let start = location, end = location
    while (word(start - 1)) start--
    while (word(end)) end++
    return location - start <= end - location ? start : end
  }

  private markerContaining(location: number): Range | null {
    if (location <= 0 || location >= this.doc.length) return null
    const id = this.doc.markAt(location)
    if (!id) return null
    const marker = this.doc.rangeOf('mark', id)
    return marker && location > marker.location ? marker : null
  }

  private isAtMarker(location: number, id: number) {
    const marker = this.doc.rangeOf('mark', id)
    return !!marker && location >= marker.location && location <= marker.location + marker.length
  }

  private isStrictlyInside(location: number, id: number) {
    const range = this.doc.rangeOf('seg', id)
    return !!range && location > range.location && location < range.location + range.length
  }

  // MARK: - On disk

  /** Writes the dictation down while the card is open. */
  private writeDown() {
    if (!this.deps.recordings || this.writeTimer) return
    this.writeTimer = setInterval(() => {
      if (this.phase.kind === 'idle') { clearInterval(this.writeTimer!); this.writeTimer = null; return }
      this.saveToDisk()
    }, WRITES_EVERY)
  }

  /** Brings the files up to what was said and written until now. Cheap when little is new: only that is copied and written. False when there was a moment it could not (see below). */
  private saveToDisk(): boolean {
    const recordings = this.deps.recordings
    if (!recordings?.isWriting) return false
    const held = [...this.stopping]
    if (this.source && this.activeID) held.push({ id: this.activeID, source: this.source, start: this.liveStart })
    const pieces: RecordingPiece[] = []
    for (const [id, { audio, take, transcribed }] of this.segments) {
      const live = held.filter(h => h.id === id).map(h => ({ source: h.source, from: h.start, to: Math.max(h.start, h.end ?? h.source.sampleCount) }))
      // One that has handed its audio over but whose promise has not run on
      // yet: a moment later it is in the segment, in its place.
      if (live.some(l => l.to > Math.max(l.from, l.source.sampleCount))) return false
      pieces.push({
        id, take, transcribed, count: audio.length + live.reduce((n, l) => n + l.to - l.from, 0),
        read: (from, to) => {
          let out: Float32Array = audio.slice(Math.min(from, audio.length), Math.min(to, audio.length)), offset = audio.length
          for (const l of live) {
            const start = Math.max(from - offset, 0), end = Math.min(to - offset, l.to - l.from)
            if (start < end) out = concat(out, l.source.samples(l.from + start, l.from + end))
            offset += l.to - l.from
          }
          return out
        },
      })
    }
    recordings.write(pieces, this.doc.runs(), this.activeID, this.nextID)
    return true
  }

  /** Whether all of the dictation is on disk; tried a second time from memory when something did not get there. */
  private isOnDisk(): boolean {
    const recordings = this.deps.recordings
    if (!recordings) return false
    if (!this.saveToDisk()) return false
    if (recordings.isSafe) return true
    recordings.rewrite()
    if (this.saveToDisk() && recordings.isSafe) return true
    this.log('recording could not be saved to disk')
    return false
  }

  /** satz is quitting: what is on the card is offered at the next start. */
  quitting() { this.saveToDisk() }

  // MARK: - Housekeeping

  private push(level: number) {
    if (this.phase.kind !== 'listening') return
    this.levels = [...this.levels.slice(1), level]
    this.changed()
  }

  private breathe() {
    if (this.breathTimer) return
    this.breathTimer = setInterval(() => {
      if (this.phase.kind === 'idle') { clearInterval(this.breathTimer!); this.breathTimer = null; return }
      this.breathBright = !this.breathBright
      this.changed()
    }, 600)
  }

  private stopEverything() {
    this.sessionToken++
    this.startToken++
    this.source?.cancel()
    this.source = null
    for (const running of this.sends.values()) running.controller.abort()
    this.sends.clear()
    this.pieces.clear()
    // Thrown away while it was cleaned up: its request stops there, the answer would be dropped anyway.
    this.cleaning?.abort()
    this.cleaning = null
    this.tails = []
    this.tailing.clear()
    this.stopping = []
    this.levels = this.levels.map(() => 0)
  }

  private reset() {
    this.startWhenDone = false
    this.transcriptionFailed = false
    this.cameFromDisk = false
    this.justSaved = null
    this.doc.clear()
    this.segments.clear()
    this.activeID = null
    this.caret = null
    this.liveStart = 0
  }

  private close() {
    this.cancelClose()
    this.stopEverything()
    this.reset()
    // Whatever was not said to be out or thrown away stays, in the list.
    this.deps.recordings?.release()
    this.phase = { kind: 'idle' }
    this.changed()
    this.onClose()
  }

  private closeLater(ms: number) {
    this.cancelClose()
    const shown = this.phase.kind
    this.closeTimer = setTimeout(() => {
      this.closeTimer = null
      // An answer that arrived meanwhile stays on the card.
      if (this.phase.kind === 'failed' && this.hasWork) return
      if (this.phase.kind === shown) this.close()
    }, ms)
  }

  private cancelClose() {
    if (this.closeTimer) clearTimeout(this.closeTimer)
    this.closeTimer = null
  }

  /** Stops timers, for tests and quitting. */
  dispose() {
    this.cancelClose()
    if (this.breathTimer) clearInterval(this.breathTimer)
    this.breathTimer = null
    if (this.writeTimer) clearInterval(this.writeTimer)
    this.writeTimer = null
    this.stopEverything()
  }
}
