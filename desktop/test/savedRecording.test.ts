import assert from 'node:assert/strict'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import test, { afterEach } from 'node:test'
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
  assert.equal(d.onDisk().length, 1)

  d.online.is = true
  await d.session.open(d.recordings.saved[0].id)
  assert.equal(phase(d.session), 'paused')
  assert.equal(d.session.plainText(), 'die ersten zwanzig minuten')
  assert.equal(d.recordings.saved.length, 0)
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

test('what is thrown away or pasted does not stay on disk', async () => {
  const d = desk(['eins', 'zwei'])
  d.online.is = true
  await talk(d, 0)
  d.session.quitting() // written down, as every five seconds
  assert.equal(d.onDisk().length, 1)
  d.session.discard()
  assert.equal(d.onDisk().length, 0)
  d.session.undoDiscard(); await settle()
  assert.equal(d.session.plainText(), 'eins')
  d.session.press(); await settle()
  assert.deepEqual(d.delivered, ['eins'])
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
