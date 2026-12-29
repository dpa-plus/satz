import { randomUUID } from 'node:crypto'
import fs from 'node:fs'
import path from 'node:path'
import type { Run } from '../core/doc'
import type { Draft, LoadedRecording, RecordingPiece, Recordings, SavedRecording } from '../core/session'
import { encodeWAV } from '../core/wav'

/**
 * Recordings on disk, from the first seconds of talking until their text is
 * out. A port of the Mac's RecordingStore and Recordings. What was said used
 * to live in memory only: a provider that refused half an hour of it, a second
 * dictation thrown away after that, a crash or a restart, and it was gone.
 *
 * One folder per dictation, readable only by the user like the history: the
 * audio as ordinary WAV files, which any player opens, and the text so far
 * with its placeholders beside them. A dictation leaves the disk when its text
 * is out, or when the user cancels it (× or Escape). One that could not be
 * transcribed stays, however short: closing its card is not cancelling it, and
 * deleting it is a button of its own.
 */
const RATE = 16_000
const HEADER = 44
const DRAFT = 'dictation.json'
const isID = (name: string) => /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i.test(name)

interface Current {
  id: string
  base: Draft
  /** Samples of each file that are on disk. */
  written: Map<string, number>
  last: string
  damaged: boolean
  kept: boolean
}

export class RecordingFiles implements Recordings {
  /** Not transcribed yet, newest first; never the one on the card. */
  saved: SavedRecording[] = []
  private current: Current | null = null
  /** Deliveries under way: their files are still there, and nothing the user has to see to. */
  private delivering = new Set<string>()
  /** The one the card let go of last, for Undo: it goes on in its files. */
  private before: Current | null = null

  constructor(private folder: string, private log: (message: string) => void = () => {}, private changed: () => void = () => {}) {
    // Without telling: satz's tray and window do not exist yet.
    this.read()
  }

  get isWriting() { return this.current !== null }
  get currentID() { return this.current?.id ?? null }
  /** Those that failed or were interrupted. In the rest nothing was heard. */
  get waiting() { return this.saved.filter(s => !s.draft.closed) }
  /** 0.5.0 and 0.5.1 kept what the user had cancelled as well. One that had failed kept its own reason. */
  get cancelled() { return this.saved.filter(s => s.draft.closed && ['Verworfen', 'Discarded'].includes(s.draft.failure ?? '')) }
  get isKept() { return this.current?.kept === true }

  folderOf(id: string) { return path.join(this.folder, id) }

  /** Reads the list again: the user may have removed a folder by hand. */
  refresh() {
    this.read()
    this.changed()
  }

  private read() {
    let names: string[] = []
    try { names = fs.readdirSync(this.folder) } catch { /* none yet */ }
    this.saved = names.filter(name => isID(name) && name !== this.current?.id && !this.delivering.has(name)).flatMap(id => {
      const draft = this.draft(id)
      const samples = draft?.segments.reduce((sum, s) => sum + this.samples(id, s.file), 0) ?? 0
      return draft && samples > 0 ? [{ id, draft, seconds: samples / RATE }] : []
    }).sort((a, b) => b.draft.started.localeCompare(a.draft.started))
  }

  // MARK: - The one on the card

  begin() {
    this.release()
    this.current = {
      id: randomUUID(), written: new Map(), last: '', damaged: false, kept: false,
      base: { started: new Date().toISOString(), runs: [], segments: [], activeID: null, nextID: 1 },
    }
  }

  /** Goes on with one from the list, in its own files. */
  resume(loaded: LoadedRecording) {
    this.release()
    this.current = {
      id: loaded.id, base: loaded.draft, last: '', damaged: false, kept: true,
      written: new Map(loaded.draft.segments.map(s => [s.file, loaded.audio.get(s.id)?.length ?? 0])),
    }
    this.saved = this.saved.filter(s => s.id !== loaded.id)
    this.changed()
  }

  /** Writes down what is new since the last time. */
  write(pieces: RecordingPiece[], runs: Run[], activeID: number | null, nextID: number) {
    const now = this.current
    if (!now || (now.written.size === 0 && !pieces.some(p => p.count > 0))) return
    const folder = this.folderOf(now.id)
    try {
      fs.mkdirSync(folder, { recursive: true, mode: 0o700 })
      for (const piece of pieces) {
        const file = `${piece.id}-${piece.take}.wav`, done = now.written.get(file) ?? 0
        // Fewer than before: a microphone that has just handed its audio
        // over, which arrives in the piece a moment later.
        if (piece.count <= done) continue
        append(path.join(folder, file), piece.read(done, piece.count))
        now.written.set(file, piece.count)
      }
      const draft: Draft = {
        ...now.base, runs, activeID, nextID,
        segments: pieces.map(p => ({ id: p.id, file: `${p.id}-${p.take}.wav`, transcribed: p.transcribed }))
          .filter(s => now.written.has(s.file)).sort((a, b) => a.id - b.id),
      }
      const text = JSON.stringify(draft)
      if (text === now.last) return
      const temporary = path.join(folder, `.${DRAFT}.new`)
      fs.rmSync(temporary, { force: true })
      fs.writeFileSync(temporary, text, { mode: 0o600 })
      fs.renameSync(temporary, path.join(folder, DRAFT))
      now.last = text
      const named = new Set(draft.segments.map(s => s.file))
      for (const file of audioFiles(folder)) if (!named.has(file)) fs.rmSync(path.join(folder, file), { force: true })
    } catch (error) {
      if (!now.damaged) this.log(`recording not written: ${(error as NodeJS.ErrnoException).code ?? error}`)
      now.damaged = true
    }
  }

  /** Everything goes to the disk again at the next `write`: some of it did not get there (a full disk). */
  rewrite() {
    if (!this.current) return
    this.erase(this.current.id)
    Object.assign(this.current, { written: new Map(), last: '', damaged: false })
  }

  /** Its transcription failed: from now on only its text or the user's Delete removes it. */
  keep(failure: string) {
    if (!this.current) return
    this.current.kept = true
    this.current.base = { ...this.current.base, failure, closed: undefined }
  }

  /** Nothing was heard in it: it stays, as one that waits for nobody. One that failed keeps saying why. */
  close(reason: string) {
    const now = this.current
    if (!now || now.kept) return
    now.base = { ...now.base, failure: reason, closed: true }
  }

  /** Whether everything said is safe on disk. */
  get isSafe() {
    const now = this.current
    return !!now && !now.damaged && now.written.size > 0 && [...now.written.keys()].every(file => fs.existsSync(path.join(this.folderOf(now.id), file)))
  }

  /** The card lets go of it; what is on disk stays and joins the list. */
  release() {
    if (!this.current) return
    this.before = this.current
    this.current = null
    this.refresh()
  }

  /** Undo, right after `release`: the same dictation, in the same files. False for any other one. */
  takeBack(id: string): boolean {
    const before = this.before
    if (!before || before.id !== id) return false
    this.release()
    this.before = null
    this.current = { ...before, last: '' }
    // Moved to the Trash in between, or never whole: written once more.
    if (!this.isSafe) this.rewrite()
    this.refresh()
    return true
  }

  /** The user cancelled it. */
  forget() {
    if (!this.current) return
    this.erase(this.current.id)
    this.release()
    this.before = null
  }

  /** The card closes while the text is being pasted: it goes once that worked, and joins the list if not. */
  handOver() {
    const now = this.current
    if (!now) return { id: null, delivered() {}, failed() {} }
    this.delivering.add(now.id)
    this.current = null
    const settle = () => { this.delivering.delete(now.id); this.refresh() }
    return { id: now.id, delivered: () => { this.erase(now.id); settle() }, failed: settle }
  }

  // MARK: - The list

  load(id: string): LoadedRecording | null {
    const draft = isID(id) ? this.draft(id) : null
    if (!draft) { this.refresh(); return null }
    return { id, draft, audio: new Map(draft.segments.map(s => [s.id, readWAV(path.join(this.folderOf(id), s.file))])) }
  }

  /** Deletes one of the list for good, once it is written anew under another name. */
  remove(id: string) {
    if (!isID(id) || id === this.current?.id) return
    this.erase(id)
    this.refresh()
  }

  private erase(id: string) {
    try { fs.rmSync(this.folderOf(id), { recursive: true, force: true }) } catch (error) {
      this.log(`recording not removed: ${(error as NodeJS.ErrnoException).code ?? error}`)
    }
  }

  private samples(id: string, file: string) {
    try { return Math.max(0, Math.floor((fs.statSync(path.join(this.folderOf(id), file)).size - HEADER) / 2)) } catch { return 0 }
  }

  /** The draft; one made up from the audio alone where the file is missing or damaged, because the audio is what cannot be said again. */
  private draft(id: string): Draft | null {
    const folder = this.folderOf(id)
    try {
      const draft = JSON.parse(fs.readFileSync(path.join(folder, DRAFT), 'utf8')) as Draft
      // Only satz's own file names: the path is built from them.
      if (typeof draft?.started === 'string' && Array.isArray(draft.runs) && Array.isArray(draft.segments) &&
          draft.segments.every(s => Number.isSafeInteger(s?.id) && /^\d+-\d+\.wav$/.test(s.file))) return draft
    } catch { /* made up below */ }
    const files = audioFiles(folder)
    if (files.length === 0) return null
    let started = new Date()
    try { started = fs.statSync(folder).birthtime } catch { /* now */ }
    return {
      started: started.toISOString(), runs: [], activeID: null, nextID: files.length + 1,
      segments: files.map((file, index) => ({ id: index + 1, file, transcribed: 0 })),
    }
  }
}

function audioFiles(folder: string): string[] {
  try {
    return fs.readdirSync(folder).filter(name => /^\d+-\d+\.wav$/.test(name)).sort((a, b) => a.localeCompare(b, 'en', { numeric: true }))
  } catch { return [] }
}

/** Adds samples to the end of a WAV, and makes it, private from its first byte. */
function append(file: string, samples: Float32Array) {
  const bytes = encodeWAV(samples, RATE)
  if (!fs.existsSync(file)) return fs.writeFileSync(file, bytes, { mode: 0o600, flush: true })
  const handle = fs.openSync(file, 'r+')
  try {
    // Whole samples only: one cut off in the middle would turn the rest to noise.
    const end = HEADER + Math.floor((fs.fstatSync(handle).size - HEADER) / 2) * 2
    fs.writeSync(handle, bytes, HEADER, bytes.length - HEADER, end)
    // The sizes in the header last: cut off before that, the file is still
    // read to its end (`readWAV`).
    const data = end + bytes.length - 2 * HEADER
    const size = Buffer.alloc(4)
    size.writeUInt32LE(36 + data); fs.writeSync(handle, size, 0, 4, 4)
    size.writeUInt32LE(data); fs.writeSync(handle, size, 0, 4, 40)
    fs.fsyncSync(handle)
  } finally { fs.closeSync(handle) }
}

/** To the end of the file, whatever its header says: cut off in the middle of a write, the header is the part that is behind. */
function readWAV(file: string): Float32Array {
  try {
    const bytes = fs.readFileSync(file)
    const samples = new Float32Array(Math.max(0, Math.floor((bytes.length - HEADER) / 2)))
    for (let i = 0; i < samples.length; i++) samples[i] = bytes.readInt16LE(HEADER + i * 2) / 0x8000
    return samples
  } catch { return new Float32Array(0) }
}
