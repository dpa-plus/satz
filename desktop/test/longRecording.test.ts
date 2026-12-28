import assert from 'node:assert/strict'
import test from 'node:test'
import { HeardPieces, pieces, transcribeLong, type LongOptions } from '../src/core/longRecording'
import { longestRequest, requestTimeout, transcribe, TranscriptionFailure, type Provider } from '../src/core/transcriber'

// A recording longer than the provider takes in one request (28.12.2026: half
// an hour through OpenRouter came back as 413 every time, and was lost). As on
// the Mac (LongRecordingTests.swift), the stand-in provider reads the audio it
// gets: every second is a "word", a burst whose level is its number, with a
// pause after it. A word cut in two, missing or sent twice shows in the text.

const RATE = 1000
const words = (from: number, to: number) => Array.from({ length: to - from }, (_, i) => from + i)
const text = (from: number, to: number) => words(from, to).map(w => `w${w}`).join(' ')
function speech(from: number, to: number) {
  const out = new Float32Array((to - from) * RATE)
  words(from, to).forEach((word, i) => out.fill(0.05 + word / 1000, i * RATE, i * RATE + (word % 10 === 9 ? 0.4 : 0.8) * RATE))
  return out
}
function heard(samples: Float32Array) {
  const out: string[] = []
  let run: number[] = []
  for (const sample of [...samples, 0]) {
    if (sample > 0.02) run.push(sample)
    else if (run.length > 0) { out.push(`w${Math.round((run[0] - 0.05) * 1000)}`); run = [] }
  }
  return out.join(' ')
}
function provider(answer: (number: number, seconds: number, words: string) => string = (_n, _s, w) => w) {
  const asked: string[] = []
  const options: LongOptions = {
    rate: RATE, longest: 20, shortest: 2,
    ask: async samples => { const w = heard(samples); asked.push(w); return answer(asked.length, samples.length / RATE, w) },
  }
  return { asked, options }
}

test('the cuts are in pauses, and the earlier ones stay where they are as the recording grows', () => {
  const all = speech(0, 100)
  const cut = pieces(all, 20 * RATE, RATE)
  assert.equal(cut[0][0], 0)
  assert.equal(cut.at(-1)![1], all.length)
  cut.slice(1).forEach(([from], i) => assert.equal(from, cut[i][1]))
  assert.ok(cut.every(([from, to]) => to > from && to - from <= 20 * RATE))
  // In the long pauses, not between any two words.
  assert.ok(cut.slice(0, -1).every(([, to]) => all[to] === 0 && Math.floor(to / RATE) % 10 === 9))
  const grown = new Float32Array(137 * RATE); grown.set(all); grown.set(speech(100, 137), all.length)
  assert.deepEqual(pieces(grown, 20 * RATE, RATE).slice(0, cut.length - 1), cut.slice(0, -1))
})

test('what fits is never cut', async () => {
  assert.deepEqual(pieces(speech(0, 20), 20 * RATE, RATE), [[0, 20 * RATE]])
  assert.deepEqual(pieces(new Float32Array(0), 20 * RATE, RATE), [[0, 0]])
  const { asked, options } = provider()
  assert.equal(await transcribeLong(speech(0, 15), options), text(0, 15))
  assert.equal(asked.length, 1)
})

test("every provider's piece fits its limit", () => {
  const wav = (p: Provider) => 44 + longestRequest(p) * 32_000
  assert.ok(Math.ceil(wav('openrouter') / 3) * 4 < 50_000_000)
  assert.ok(Math.ceil(wav('google') / 3) * 4 < 19_000_000)
  for (const p of ['openai', 'groq', 'custom'] as const) assert.ok(wav(p) < 25_000_000)
})

test('a long one comes back whole and in order, and says how far it is', async () => {
  const { asked, options } = provider()
  const steps: string[] = []
  assert.equal(await transcribeLong(speech(0, 137), { ...options, progress: (done, of) => steps.push(`${done}/${of}`) }), text(0, 137))
  assert.ok(asked.length >= 7)
  assert.deepEqual(steps, Array.from({ length: asked.length + 1 }, (_, i) => `${i}/${asked.length}`))
})

test('a provider with a lower limit than satz believes gets smaller pieces, and is not tried with the big ones again', async () => {
  const { asked, options } = provider((_n, seconds, w) => { if (seconds > 8) throw new TranscriptionFailure('tooLarge', 413); return w })
  const memory = { ...options, longest: 60, heard: new HeardPieces() }
  assert.equal(await transcribeLong(speech(0, 50), memory), text(0, 50))
  const before = asked.length
  assert.equal(await transcribeLong(speech(0, 50), memory), text(0, 50))
  assert.equal(asked.length, before)
})

test('a retry asks only for what is missing, and another model for all of it', async () => {
  let broken = true
  const { asked, options } = provider((_n, _s, w) => { if (broken && w.includes('w45')) throw new TranscriptionFailure('offline'); return w })
  const memory = { ...options, heard: new HeardPieces() }
  await assert.rejects(transcribeLong(speech(0, 137), memory), { kind: 'offline' })
  const first = asked.filter(w => !w.includes('w45'))
  assert.ok(first.length > 0)
  broken = false
  assert.equal(await transcribeLong(speech(0, 137), memory), text(0, 137))
  for (const w of first) assert.equal(asked.filter(a => a === w).length, 1)
  const before = asked.length
  await transcribeLong(speech(0, 137), { ...memory, identity: 'another' })
  assert.ok(asked.length - before >= 7)
})

test('a provider that is down is not asked for ever smaller pieces', async () => {
  const { asked, options } = provider(() => { throw new TranscriptionFailure('server', 503) })
  await assert.rejects(transcribeLong(speech(0, 137), options), { kind: 'server', status: 503 })
  assert.ok(asked.length <= 4, `${asked.length}`)
})

test('a piece that comes back empty is not passed off as a whole text', async () => {
  const { asked, options } = provider((_n, _s, w) => (w.includes('w45') ? '' : w))
  await assert.rejects(transcribeLong(speech(0, 137), options), { kind: 'partMissing' })
  assert.equal(asked.filter(w => w.includes('w45')).length, 2)
})

test('an empty answer for a whole recording is asked for again on Retry', async () => {
  const { options } = provider((n, _s, w) => (n === 1 ? '' : w))
  const memory = { ...options, heard: new HeardPieces() }
  assert.equal(await transcribeLong(speech(0, 5), memory), '')
  assert.equal(await transcribeLong(speech(0, 5), memory), text(0, 5))
})

test('pieces that share the line get the time for it', async () => {
  const shared = new Set<number>()
  const { options } = provider()
  const noting: LongOptions = { ...options, ask: async (samples, sharing) => { shared.add(sharing); return heard(samples) } }
  await transcribeLong(speech(0, 15), noting)
  assert.deepEqual([...shared], [1])
  await transcribeLong(speech(0, 50), noting)
  assert.deepEqual([...shared], [1, 2])
  // Ten minutes alone, and beside another: 410 s for both on 1 Mbit/s.
  const wav = 44 + 600 * 32_000
  assert.equal(requestTimeout(undefined, wav), 330_000)
  assert.equal(requestTimeout(undefined, wav, 2), 630_000)
})

test('a long silence in the middle is not sent', async () => {
  const { options } = provider((_n, _s, w) => w || 'Vielen Dank.')
  const all = new Float32Array(120 * RATE); all.set(speech(0, 30)); all.set(speech(30, 60), 90 * RATE)
  assert.equal(await transcribeLong(all, options), text(0, 60))
})

test('a discarded one sends nothing more', async () => {
  const controller = new AbortController()
  const { asked, options } = provider((n, _s, w) => { if (n === 2) controller.abort(); return w })
  await assert.rejects(transcribeLong(speech(0, 137), { ...options, signal: controller.signal }), { name: 'AbortError' })
  assert.ok(asked.length <= 3)
})

test('a fault of the provider is asked about once more by itself; a refused key is not', async () => {
  const settings = { provider: 'openai' as const, model: '', vocabulary: [], removesFillers: false }
  const answers = (list: [number, string][]) => {
    let requests = 0
    const fetcher = (async () => { const [status, body] = list[requests++]; return new Response(body, { status }) }) as never
    return { fetcher, count: () => requests }
  }
  const twice = answers([[502, ''], [200, '{"text":"Doch noch."}']])
  assert.equal(await transcribe(settings, new Uint8Array(100), 'k', twice.fetcher, undefined, async () => {}), 'Doch noch.')
  const refused = answers([[401, ''], [200, '{"text":"nein"}']])
  await assert.rejects(transcribe(settings, new Uint8Array(100), 'k', refused.fetcher, undefined, async () => {}), { kind: 'unauthorized' })
  assert.equal(refused.count(), 1)
})
