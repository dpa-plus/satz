import { de } from '../core/language'
import type { CleanupOutcome } from '../core/session'
import type { Foreground } from './foreground'
import type { HistoryPersistenceIssue, HistoryPersistenceResult } from '../core/history'

/**
 * A finished text on its way to where the user was typing: back to the
 * window the dictation started in and, where it is known, the text field in
 * it, then the paste. It lives apart from main.ts so a test can run it (unit
 * tests do not reach main.ts).
 */
export interface Outcome { pasted: boolean; reason?: string; historyIssue?: HistoryPersistenceIssue }

// Delay both handback and the next automated paste. A busy editor can
// read the clipboard well after the old one-second deadline.
export const PASTE_TAKES = 2500

export interface DeliveryDeps {
  /** Test mode: texts are recorded instead of pasted. */
  records: boolean
  windows: Pick<Foreground, 'restore' | 'restoreField' | 'isTerminal' | 'requiresTarget' | 'stillFocused'>
  /** paste.ts: the clipboard, the keystroke, the clipboard back. */
  paste(text: string, keyTap: () => void, keepsOnClipboard: boolean, log: (message: string) => void, verify?: () => Promise<boolean>): Promise<Outcome>
  keyTap(terminal: boolean): void
  writeClipboard(text: string): void | Promise<void>
  keepsOnClipboard(): boolean
  /** `cleanup`: what cleanup did, when it was on (the original and "ok" or why it failed). */
  addHistory(text: string, pasted: boolean, cleanup?: CleanupOutcome): HistoryPersistenceResult | void
  /** The text is done with: noted for tests, and the windows that show the history are told. */
  delivered(text: string): void
  log(message: string): void
  /** Waiting for the shortcut keys to come up and an earlier paste to be consumed. */
  sleep?(ms: number): Promise<void>
}

export function makeDelivery(deps: DeliveryDeps) {
  const sleep = deps.sleep ?? ((ms: number) => new Promise<void>(resolve => setTimeout(resolve, ms)))
  /**
   * After the paste, whatever the history does: a history that could not be
   * written (a full disk) made a pasted text "Nicht eingefügt", and its
   * restore pasted it a second time.
   */
  const done = (text: string, pasted: boolean, cleanup?: CleanupOutcome) => {
    let historyIssue: HistoryPersistenceIssue | undefined
    try {
      const saved = deps.addHistory(text, pasted, cleanup)
      if (saved?.status === 'failed') historyIssue = saved.issue
    } catch (error) {
      deps.log(`history: not saved (${(error as Error)?.message ?? error})`)
      historyIssue = 'saveFailed'
    }
    if (historyIssue) deps.log(`history: not saved (${historyIssue})`)
    deps.delivered(text)
    return historyIssue ? { historyIssue } : {}
  }
  let previous = Promise.resolve()
  let clipboardBusyUntil = 0

  /**
   * @param target where this dictation started, noted when it began. Handed
   *   in with the text, not read from a variable once the 120 ms are over: a
   *   dictation started meanwhile replaced it, and the text went to the
   *   window of the next one.
   * @param cleanup what cleanup did, for the history.
   */
  function deliver(text: string, target: Promise<string | null>, cleanup?: CleanupOutcome): Promise<Outcome> {
    if (deps.records) return Promise.resolve({ pasted: true, ...done(text, true, cleanup) })
    // Wait before changing focus or touching the clipboard, even for the
    // clipboard-only fallback. A failed operation must not stall later ones.
    const captured = target.catch(() => null)
    const run = previous.then(async () => {
      await sleep(Math.max(120, Math.ceil(clipboardBusyUntil - performance.now())))
      return send(text, await captured, cleanup)
    })
    previous = run.then(() => {}, () => {})
    return run
  }

  async function send(text: string, window: string | null, cleanup?: CleanupOutcome): Promise<Outcome> {
    // Back to the window the dictation started in, or onto the clipboard:
    // pasted into whatever was in front, the text went to the wrong app.
    if (!window && deps.windows.requiresTarget) {
      await deps.writeClipboard(text)
      deps.log('paste: no reliable destination')
      return { pasted: false, reason: de('Auf der Zwischenablage. Mit Strg+V einfügen.', 'On the clipboard. Paste with Ctrl+V.'), ...done(text, false, cleanup) }
    }
    if (window && !(await deps.windows.restore(window))) {
      await deps.writeClipboard(text)
      deps.log('paste: the window the dictation started in is gone or would not come back')
      return { pasted: false, reason: de('Auf der Zwischenablage, das Fenster ist nicht mehr da.', 'On the clipboard, the window is gone.'), ...done(text, false, cleanup) }
    }
    // The right window says nothing about the field in it: the user may have
    // clicked into another one while the text was on its way, or the page
    // removed it. Ctrl+V then went into the other field, or to a button and
    // counted as pasted (Codex VM-02). The Mac does the same (Paster.swift).
    if (window && deps.windows.restoreField && !(await deps.windows.restoreField(window))) {
      await deps.writeClipboard(text)
      deps.log('paste: the text field the dictation started in is gone or would not take the keyboard back')
      return { pasted: false, reason: de('Auf der Zwischenablage, das Textfeld ließ sich nicht mehr auswählen.', 'On the clipboard, the text field could not be selected again.'), ...done(text, false, cleanup) }
    }
    const terminal = window ? await deps.windows.isTerminal(window) : false
    const verify = window && deps.windows.stillFocused ? deps.windows.stillFocused.bind(deps.windows, window) : undefined
    const outcome = await deps.paste(text, () => deps.keyTap(terminal), deps.keepsOnClipboard(), deps.log, verify)
    if (outcome.pasted) clipboardBusyUntil = performance.now() + PASTE_TAKES
    deps.log(`paste: ${outcome.pasted ? 'sent Ctrl+V' : 'clipboard only'}, ${text.length} characters`)
    return { ...outcome, ...done(text, outcome.pasted, cleanup) }
  }

  // At quit, the card can already be hidden while a finished text is
  // waiting behind an earlier paste. Do not lose that text or restore the
  // clipboard before the last editor has had its turn to read it.
  async function drain() {
    for (;;) {
      const queued = previous
      await queued
      const remaining = Math.ceil(clipboardBusyUntil - performance.now())
      if (remaining > 0) await sleep(remaining)
      if (queued === previous) return
    }
  }

  return Object.assign(deliver, { drain })
}
