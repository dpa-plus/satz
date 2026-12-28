import { hasSpeech, isSteady, pieceThreshold, speechSeconds, speechThreshold } from './speech'
import { TranscriptionFailure } from './transcriber'

/**
 * A recording longer than a provider takes in one request, sent as a few. A
 * port of LongRecording.swift.
 *
 * Cutting costs accuracy (a piece cut mid-sentence came back with 18 % wrong
 * words), so a recording that fits goes out whole, as ever. But OpenRouter
 * refuses a body over 50 MB (`413`, measured 28.12.2026), which is twenty
 * minutes of speech, and refused it the same way on every retry: half an hour
 * of talking could never be written. Past `longest` it is cut in the longest
 * pause near the end of each stretch, where a sentence ends, and the texts are
 * joined in order.
 */
export type Range = readonly [from: number, to: number]

/** A breath between words is a tenth of a second, between sentences about half of one: the quietest four tenths are a real pause. */
const pauseFrames = 4
/** How far back from the limit a pause is looked for, in seconds. */
const searched = 60
/** Pieces on their way at once. More would share the same upload line and run into their timeouts together. */
const lanes = 2

/** The middle of the quietest pause between `from` and `to`. */
function quietest(samples: Float32Array, from: number, to: number, rate: number): number {
  const frame = Math.max(1, Math.floor(rate / 10))
  const energies: number[] = []
  for (let at = from; at + frame <= to; at += frame) {
    let energy = 0
    for (let i = at; i < at + frame; i++) energy += samples[i] * samples[i]
    energies.push(energy)
  }
  if (energies.length < pauseFrames) return from + Math.max(1, Math.floor((to - from) / 2))
  let best = 0, least = Infinity
  for (let at = 0; at + pauseFrames <= energies.length; at++) {
    let energy = 0
    for (let k = at; k < at + pauseFrames; k++) energy += energies[k]
    if (energy < least) { least = energy; best = at }
  }
  return from + best * frame + (pauseFrames * frame) / 2
}

/**
 * The pieces, in order, together exactly the recording, none longer than
 * `longest` samples. Where a piece ends depends only on the audio up to there:
 * a recording that goes on keeps its earlier pieces, and HeardPieces does not
 * send them again.
 */
export function pieces(samples: Float32Array, longest: number, rate = 16_000): Range[] {
  const limit = Math.max(1, Math.floor(longest))
  const out: Range[] = []
  let start = 0
  while (samples.length - start > limit) {
    const end = start + limit
    const cut = quietest(samples, Math.max(start + Math.floor(limit / 2), end - searched * rate), end, rate)
    out.push([start, cut])
    start = cut
  }
  out.push([start, samples.length])
  return out
}

/** Two halves, cut in the best pause of the middle third. */
function halves(samples: Float32Array, [from, to]: Range, rate: number): Range[] {
  const third = Math.floor((to - from) / 3)
  const cut = quietest(samples, from + third, to - third, rate)
  return [[from, cut], [cut, to]]
}

/**
 * What came back for the pieces of one recording, so a retry after one of
 * them failed sends that one and not the whole half hour again. Good for one
 * recording that only grows at its end; a new one gets its own.
 */
export class HeardPieces {
  readonly texts = new Map<string, string>()
  /** The halves of a piece the provider would not take whole. */
  readonly halved = new Map<string, Range[]>()
}

export interface LongOptions {
  /** One request: the text of these samples, with `sharing` of them on the upload line at once. Throws TranscriptionFailure. */
  ask(samples: Float32Array, sharing: number): Promise<string>
  /** Seconds of audio in one request (`longestRequest`). */
  longest: number
  /** No piece is halved into less than this many seconds, whatever the provider says. */
  shortest?: number
  rate?: number
  /** What a text depends on besides the audio: after a change of provider, model or word list a piece is asked for again. */
  identity?: string
  heard?: HeardPieces
  /** Pieces done, and how many there are. */
  progress?(done: number, of: number): void
  signal?: AbortSignal
}

/**
 * Whether less audio in one request may get through: over the provider's
 * limit, or its model did not finish in the time the provider gives it
 * (OpenRouter: 60 seconds), which comes back as a server fault.
 */
const isTooLarge = (error: unknown) => error instanceof TranscriptionFailure && error.kind === 'tooLarge'
const isServerFault = (error: unknown) => error instanceof TranscriptionFailure && error.kind === 'server' &&
  error.status !== undefined && (error.status === 408 || (error.status >= 500 && error.status < 600))

const joined = (texts: string[]) => texts.map(text => text.replace(/^[ \t]+|[ \t]+$/g, '')).filter(Boolean).join(' ')

/** The text of a recording, however long it is. */
export async function transcribeLong(samples: Float32Array, options: LongOptions): Promise<string> {
  const rate = options.rate ?? 16_000
  const heard = options.heard ?? new HeardPieces()
  const ranges = pieces(samples, options.longest * rate, rate)
  const whole = speechThreshold(samples, rate)
  const sharing = ranges.length > 1 ? lanes : 1
  const key = ([from, to]: Range) => `${from}-${to}|${options.identity ?? ''}`

  /** One piece's text; in halves when the provider will not take it whole. */
  async function textOf(range: Range, isWhole: boolean, mayHalve = true): Promise<string> {
    const known = heard.texts.get(key(range))
    if (known !== undefined) return known
    const piece = samples.subarray(range[0], range[1])
    if (!heard.halved.has(key(range))) {
      const threshold = pieceThreshold(piece, whole, rate)
      if (!isWhole && !hasSpeech(piece, rate, threshold)) return ''
      try {
        let text = await options.ask(piece, sharing)
        if (text === '' && !isWhole) {
          // Joined as it is, a piece that came back empty would be ten minutes
          // missing from the middle of a text that looks complete. Asked once
          // more, then said; but a cough or a fan in a long silence has no
          // words to miss.
          text = await options.ask(piece, sharing)
          if (text === '' && speechSeconds(piece, rate, threshold) > 3 && !isSteady(piece, rate)) throw new TranscriptionFailure('partMissing')
        }
        // Never an empty whole: Retry has to ask, not remember it.
        if (text !== '' || !isWhole) heard.texts.set(key(range), text)
        return text
      } catch (error) {
        // A provider that is down is asked for one pair of halves, not for
        // ever smaller ones; one with a limit until it takes them.
        const helps = isTooLarge(error) || (mayHalve && isServerFault(error))
        if (!helps || piece.length < 2 * (options.shortest ?? 60) * rate) throw error
        heard.halved.set(key(range), halves(samples, range, rate))
      }
    }
    const texts: string[] = []
    for (const half of heard.halved.get(key(range))!) texts.push(await textOf(half, false, false))
    return joined(texts)
  }

  if (ranges.length === 1) return textOf(ranges[0], true)
  const texts = new Array<string>(ranges.length).fill('')
  let next = 0, done = 0
  let failed = false, failure: unknown
  options.progress?.(0, ranges.length)
  // One that failed stops the ones not yet sent; the one still on its way is
  // waited for, so its text is there for the retry.
  await Promise.all(Array.from({ length: lanes }, async () => {
    while (next < ranges.length && !failed && !options.signal?.aborted) {
      const index = next++
      try {
        texts[index] = await textOf(ranges[index], false)
        options.progress?.(++done, ranges.length)
      } catch (error) {
        if (!failed) { failed = true; failure = error }
      }
    }
  }))
  if (failed) throw failure
  if (options.signal?.aborted) throw new DOMException('The transcription was canceled', 'AbortError')
  return joined(texts)
}
