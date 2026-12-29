import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test, { afterEach } from 'node:test'
import type { AudioSource } from '../src/core/session'
import { TranscriptionFailure } from '../src/core/transcriber'
import { decodeWAV } from '../src/core/wav'
import { RecordingFiles } from '../src/main/recordings'
import { savedTitle, savedWhy } from '../src/core/status'
import { decode, disposeAll, phase, settle, setup, type Options } from './sessionHarness'

// 28.12.2026: twenty minutes of talking, a provider that refused them, and the
// recording was gone with the next one thrown away. What was said stays on
// disk until its text is out. As SavedRecordingTests.swift on the Mac.

const folders: string[] = []
function scratch() {
  const folder = path.join(fs.mkdtempSync(path.join(os.tmpdir(), 'satz-recordings-')), 'recordings')
  folders.push(path.dirname(folder))
  return folder
}
afterEach(() => { disposeAll(); for (const folder of folders.splice(0)) fs.rmSync(folder, { recursive: true, force: true }) })

function desk(scripts: string[], options: Options = {}, folder = scratch()) {
  const online = { is: false }
  const recordings = new RecordingFiles(folder)
  const made = setup(scripts, { transcribe: async samples => { if (!online.is) throw new TranscriptionFailure('offline'); return decode(samples) }, ...options, recordings })
  /** What another start of satz would find. */
  const onDisk = () => new RecordingFiles(folder).saved
  return { ...made, recordings, online, folder, onDisk }
}
/** Starts a dictation and says all of its script. */
const talk = async (d: ReturnType<typeof desk>, index: number) => { d.session.press(); await settle(); d.sources[index].say() }

test('a refused recording survives the next one being thrown away, and is written later', async () => {
  const d = desk(['die ersten zwanzig minuten', 'kurz'])
  await talk(d, 0)
  d.session.press(); await settle()
  assert.deepEqual(d.session.phase, { kind: 'failed', message: 'No connection', canRetry: true })
  d.session.press(); await settle() // the shortcut starts the next one at once
  assert.equal(phase(d.session), 'listening')
  assert.equal(d.recordings.saved.length, 1)
  assert.equal(d.recordings.saved[0].draft.failure, 'No connection')
  d.sources[1].say()
  d.session.discard() // this is what used to be the end of the first one
  assert.equal(phase(d.session), 'discarded')
  assert.equal(d.onDisk().length, 1, 'cancelled, not refused: that one leaves nothing')

  d.online.is = true
  await d.session.open(d.recordings.waiting[0].id)
  assert.equal(phase(d.session), 'paused')
  assert.equal(d.session.plainText(), 'die ersten zwanzig minuten')
  assert.equal(d.recordings.waiting.length, 0)
  assert.equal(d.onDisk().length, 1, 'not gone before it is out')
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['die ersten zwanzig minuten'])
  assert.equal(d.onDisk().length, 0)
})

test('× on a failed card keeps the recording; a second one only closes the notice', async () => {
  const d = desk(['nicht verlieren'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  assert.equal(phase(d.session), 'saved')
  d.session.discard()
  assert.equal(phase(d.session), 'idle')
  assert.equal(d.onDisk().length, 1)
})

test('Retry delivers and leaves nothing behind', async () => {
  const d = desk(['doch noch'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.online.is = true
  d.session.retry(); await settle()
  assert.deepEqual(d.delivered, ['doch noch'])
  assert.equal(d.onDisk().length + d.recordings.saved.length, 0)
})

// 29.12.2026: every dictation the user had changed their mind about was still
// on the disk, and stayed there.
test('cancelling leaves nothing on the disk, and Undo still works', async () => {
  const d = desk(['doch gebraucht'])
  d.online.is = true
  await talk(d, 0)
  d.session.quitting() // written, as it is every few seconds
  assert.equal(d.onDisk().length, 1)
  d.session.discard()
  assert.equal(phase(d.session), 'discarded')
  assert.deepEqual(fs.readdirSync(d.folder), [])
  assert.equal(d.recordings.saved.length, 0)
  d.session.undoDiscard(); await settle()
  assert.equal(d.session.plainText(), 'doch gebraucht')
  d.session.quitting()
  assert.equal(d.onDisk().length, 1)
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['doch gebraucht'])
  assert.equal(d.onDisk().length, 0)
})

test('cancelling while it is written leaves nothing either', async () => {
  let answer!: () => void
  const waiting = new Promise<void>(resolve => { answer = resolve })
  const d = desk(['zu spät'], { transcribe: async samples => { await waiting; return decode(samples) } })
  await talk(d, 0)
  d.session.press(); await settle()
  assert.equal(phase(d.session), 'finishing')
  assert.equal(d.onDisk().length, 1)
  d.session.discard()
  assert.equal(phase(d.session), 'discarded')
  answer(); await settle()
  assert.deepEqual(d.delivered, [])
  assert.deepEqual(fs.readdirSync(d.folder), [])
})

test('what earlier versions kept of cancelled ones is told apart from everything else', () => {
  const folder = scratch()
  const reasons: [string | undefined, boolean | undefined][] = [['Discarded', true], ['Verworfen', true], ['Nothing heard', true], ['Not understood', undefined], [undefined, undefined]]
  reasons.forEach(([failure, closed], index) => {
    const files = new RecordingFiles(folder)
    files.begin()
    if (closed) files.close(failure!)
    else if (failure) files.keep(failure)
    files.write([{ id: 1, take: 0, transcribed: 0, count: (index + 1) * 16_000, read: (a, b) => new Float32Array(b - a).fill(0.1) }], [], null, 2)
    files.release()
  })
  const files = new RecordingFiles(folder)
  assert.equal(files.saved.length, 5)
  assert.deepEqual(files.cancelled.map(s => s.seconds).sort(), [1, 2])
})

test('Undo after a failure goes on in the same files', async () => {
  const d = desk(['ja', ' und nein'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  assert.equal(phase(d.session), 'saved')
  d.online.is = true
  const id = d.recordings.saved[0].id
  d.session.undoDiscard(); await settle()
  assert.equal(d.session.plainText(), 'ja')
  assert.equal(d.recordings.currentID, id)
  assert.equal(d.recordings.saved.length, 0)
  d.session.toggleMicrophone(); await settle()
  d.sources[1].say(); d.session.quitting()
  assert.equal(d.onDisk()[0].draft.closed, undefined)
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['ja und nein'])
  assert.equal(d.onDisk().length, 0)
})

test('Undo after the files went to the Trash writes them again', async () => {
  const d = desk(['noch da'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  d.online.is = true
  fs.rmSync(d.recordings.folderOf(d.recordings.saved[0].id), { recursive: true })
  d.session.undoDiscard(); await settle()
  d.session.quitting()
  assert.equal(d.onDisk().length, 1)
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['noch da'])
})

test('Undo after a failure that fails again says so', async () => {
  const d = desk(['nochmal'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  d.session.undoDiscard()
  assert.equal(phase(d.session), 'paused')
  await settle()
  assert.equal(phase(d.session), 'failed')
  d.session.discard()
  assert.equal(d.recordings.waiting.length, 1)
})

test('a text the user does not want is not kept as a recording', async () => {
  const d = desk(['fertig'])
  d.online.is = true
  await talk(d, 0)
  d.session.toggleMicrophone(); await settle()
  assert.equal(d.session.plainText(), 'fertig')
  d.session.discard()
  assert.equal(phase(d.session), 'discarded')
  assert.equal(d.onDisk().length, 0)
  d.session.undoDiscard(); await settle()
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['fertig'])
  assert.equal(d.onDisk().length, 0)
})

/** A microphone that hears `seconds` of a quiet room. */
class Room implements AudioSource {
  constructor(private seconds: number) {}
  async start() {}
  get sampleCount() { return this.seconds * 16_000 }
  samples(from: number, to: number) { return new Float32Array(Math.max(0, Math.min(to, this.sampleCount) - from)).fill(0.0001) }
  async finishSamples() { return this.samples(0, this.sampleCount) }
  cancel() {}
}

test('what seemed silent is kept, and sent when asked for by name', async () => {
  let asked = 0, answer = 'ganz leise'
  const d = desk([], { realGate: true, makeSource: () => new Room(3), transcribe: async () => { asked++; return answer } })
  d.session.press(); await settle()
  d.session.press(); await settle()
  assert.deepEqual(d.session.phase, { kind: 'failed', message: 'Nothing heard', canRetry: false })
  assert.equal(asked, 0)
  assert.deepEqual(d.recordings.saved.map(s => [s.seconds, s.draft.failure]), [[3, 'Nothing heard']])
  assert.equal(d.recordings.waiting.length, 0)
  d.session.discard()
  answer = ''
  await d.session.open(d.recordings.saved[0].id)
  assert.equal(phase(d.session), 'failed', 'not an empty card that says Paused')
  assert.equal(d.recordings.saved.length, 1)
  d.session.discard()
  answer = 'ganz leise'
  await d.session.open(d.recordings.saved[0].id)
  assert.equal(asked, 2)
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['ganz leise'])
  assert.equal(d.onDisk().length, 0)
})

test('the shortcut hit by mistake leaves nothing', async () => {
  const d = desk([], { realGate: true, makeSource: () => new Room(1) })
  d.session.press(); await settle()
  d.session.press(); await settle()
  assert.equal(phase(d.session), 'failed')
  d.session.press(); await settle()
  d.session.discard()
  assert.equal(phase(d.session), 'discarded')
  assert.equal(d.onDisk().length, 0)
})

test('quitting in the middle is offered at the next start, and the next words go where they were to go', async () => {
  const d = desk(['Erster Satz.', 'x'])
  d.online.is = true
  await talk(d, 0)
  d.session.toggleMicrophone(); await settle()
  assert.equal(d.session.plainText(), 'Erster Satz.')
  d.session.userMovedCaret(0)
  d.session.toggleMicrophone(); await settle()
  d.session.quitting()

  const next = desk(['Ganz vorne.'], {}, d.folder)
  next.online.is = true
  assert.equal(next.recordings.saved.length, 1)
  await next.session.open(next.recordings.saved[0].id)
  assert.equal(next.session.plainText(), 'Erster Satz.')
  next.session.toggleMicrophone(); await settle()
  next.sources[0].say()
  next.session.press(); await settle()
  assert.deepEqual(next.delivered, ['Ganz vorne. Erster Satz.'])
  assert.equal(next.onDisk().length, 0)
})

test('the next dictation asked for while this one fails still starts', async () => {
  let refuse!: () => void
  const waiting = new Promise<void>(resolve => { refuse = resolve })
  const d = desk(['eins', 'zwei'], { transcribe: async () => { await waiting; throw new TranscriptionFailure('timedOut') } })
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.press() // the user goes on talking
  refuse(); await settle()
  assert.equal(phase(d.session), 'listening')
  assert.equal(d.sources.length, 2)
  assert.equal(d.recordings.saved.length, 1)
})

test('a saved one that fails again says so and stays', async () => {
  const d = desk(['nochmal'])
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  await d.session.open(d.recordings.saved[0].id)
  assert.equal(phase(d.session), 'failed')
  d.session.discard()
  assert.equal(phase(d.session), 'saved')
  assert.equal(d.onDisk().length, 1)
})

test('a disk that takes nothing leaves the old way back', async () => {
  const folder = scratch()
  fs.writeFileSync(folder, '') // a file where the folder should be
  const d = desk(['nur im speicher'], {}, folder)
  await talk(d, 0)
  d.session.press(); await settle()
  d.session.discard()
  assert.equal(phase(d.session), 'discarded')
  assert.ok([...d.session.discarded!.segments.values()].some(s => s.audio.length > 0))
})

test('a paste that threw keeps the files until the restored text is out', async () => {
  let broken = true
  const out: string[] = []
  const d = desk(['wichtig'], { deliver: async text => { if (broken) throw new Error('clipboard refused'); out.push(text); return { pasted: true } } })
  d.online.is = true
  await talk(d, 0)
  d.session.press(); await settle()
  assert.equal(phase(d.session), 'failed')
  assert.equal(d.onDisk().length, 1)
  broken = false
  d.session.restoreLast(); await settle()
  assert.equal(d.onDisk().length, 1, 'one, not two')
  d.session.press(); await settle()
  assert.deepEqual(out, ['wichtig'])
  assert.equal(d.onDisk().length, 0)
})

test('the files are ordinary WAVs, private, and read to the end when satz was cut off mid-write', async () => {
  const d = desk(['abcdefghij'])
  d.session.press(); await settle()
  d.sources[0].say(4); d.session.quitting()
  d.sources[0].say(4); d.session.quitting()
  const [saved] = d.onDisk(), folder = d.recordings.folderOf(saved.id), file = path.join(folder, saved.draft.segments[0].file)
  assert.equal(decode(decodeWAV(new Uint8Array(fs.readFileSync(file))).samples), 'abcdefgh')
  if (process.platform !== 'win32') {
    assert.equal(fs.statSync(file).mode & 0o777, 0o600)
    assert.equal(fs.statSync(folder).mode & 0o777, 0o700)
  }
  // Cut off in the middle of a sample.
  fs.appendFileSync(file, Buffer.from([1]))
  const next = desk(['XY'], {}, d.folder)
  next.online.is = true
  await next.session.open(saved.id)
  assert.equal(next.session.plainText(), 'abcdefgh')
  next.session.toggleMicrophone(); await settle()
  next.sources[0].say()
  // The file itself, not what is in memory: the odd byte must not turn what follows into noise.
  next.session.quitting()
  assert.equal(decode(decodeWAV(new Uint8Array(fs.readFileSync(file))).samples), 'abcdefghXY')
  next.session.press(); await settle()
  assert.deepEqual(next.delivered, ['abcdefghXY'])
})

test('audio without a readable draft is still offered; anything else in the folder is left alone', () => {
  const folder = scratch(), id = '0b0e7c1e-6f0a-4a53-9a55-000000000001'
  const d = new RecordingFiles(folder)
  d.begin()
  d.write([{ id: 2, take: 0, transcribed: 0, count: 16_000, read: (a, b) => new Float32Array(b - a).fill(0.1) }], [], null, 3)
  d.release()
  fs.renameSync(d.folderOf(d.saved[0].id), d.folderOf(id))
  fs.writeFileSync(path.join(d.folderOf(id), 'dictation.json'), '{"started":')
  fs.mkdirSync(path.join(folder, 'notes'))
  const found = new RecordingFiles(folder).saved
  assert.deepEqual(found.map(s => [s.id, s.seconds, s.draft.segments[0].file]), [[id, 1, '2-0.wav']])
})

test('a draft that names a file elsewhere is not believed', () => {
  const folder = scratch(), id = '0b0e7c1e-6f0a-4a53-9a55-000000000002'
  fs.mkdirSync(path.join(folder, id), { recursive: true })
  fs.writeFileSync(path.join(folder, id, 'dictation.json'), JSON.stringify({ started: '2026-12-28T10:00:00Z', runs: [], segments: [{ id: 1, file: '../../secret.wav', transcribed: 0 }], activeID: null, nextID: 2 }))
  const files = new RecordingFiles(folder)
  assert.deepEqual(files.saved, [])
  assert.equal(files.load(id), null)
  assert.equal(files.load('../..'), null)
})

test('the list says how long and why', () => {
  const now = new Date(2026, 11, 28, 15, 0)
  const saved = { seconds: 1873, draft: { started: new Date(2026, 11, 28, 14, 5).toISOString(), failure: 'Timed out' } }
  assert.match(savedTitle(saved, 'de', now), /^31 min · 14:05$/)
  assert.match(savedTitle({ seconds: 0.2, draft: { started: new Date(2026, 11, 27, 9, 12).toISOString() } }, 'en', now), /^1 s · Dec 27/)
  assert.equal(savedWhy(saved, 'en'), 'Timed out')
  assert.equal(savedWhy({ draft: {} }, 'de'), 'Unterbrochen')
})
