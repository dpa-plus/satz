import assert from 'node:assert/strict'
import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process'
import { afterEach, test } from 'node:test'
import { Session } from '../src/core/session'
import { replacement, standardReplacements } from '../src/core/replacements'
import { makeDelivery, type DeliveryDeps } from '../src/main/delivery'
import { WindowsForeground, X11Foreground } from '../src/main/foreground'
import { PowerShellHelper } from '../src/main/powershell'
import { deferred, disposeAll, FakeSource, flush, settle, setup } from './sessionHarness'

afterEach(disposeAll)

function route(windows: DeliveryDeps['windows']) {
  let clipboard = ''
  const history: [string, boolean][] = [], pasted: string[] = []
  const deps: DeliveryDeps = {
    records: false, windows, sleep: async () => {},
    paste: async (text, keyTap, _keep, _log, verify) => {
      clipboard = text
      if (verify && !(await verify())) return { pasted: false }
      keyTap()
      return { pasted: true }
    },
    keyTap: terminal => { pasted.push((terminal ? 'terminal ' : '') + clipboard) },
    writeClipboard: text => { clipboard = text },
    keepsOnClipboard: () => false,
    addHistory: (text, didPaste) => { history.push([text, didPaste]) },
    delivered() {}, log() {},
  }
  return { deps, history, pasted, get clipboard() { return clipboard } }
}

test('Tray restore targets the field chosen now, even after another dictation. Immediate Undo retains its own field.', async () => {
  let focus = 'first'
  const targets: string[] = []
  const { deps } = route({ restore: async id => { targets.push(id); return true }, isTerminal: async () => false })
  const deliver = makeDelivery(deps)
  let target: Promise<string | null> = Promise.resolve(null)
  const { session, sources } = setup(['draft', 'next message', 'discarded and undone'], { deliver: text => deliver(text, target) })
  session.onBegin = () => { target = Promise.resolve(focus) }
  session.press(); await settle(); sources[0].say(); session.toggleMicrophone(); await settle(); session.discard()
  focus = 'second'
  session.press(); await settle(); sources[1].say(); session.press(); await settle()
  focus = 'third'
  session.restoreLast(); await settle()
  // The target belongs to Restore, not the next window visited while correcting the draft.
  focus = 'fourth'
  session.press(); await settle()
  session.press(); await settle(); sources[2].say(); session.discard()
  focus = 'fifth'
  session.undoDiscard(); await settle(); session.press(); await settle()
  assert.deepEqual(targets, ['second', 'third', 'fourth'])
})

test('A refused tray restore during dictation never changes the active target', async () => {
  const { session, sources } = setup(['first', 'second'])
  let captures = 0
  session.onBegin = () => { captures++ }
  session.press(); await settle(); sources[0].say(); session.discard()
  session.press(); await settle()
  session.restoreLast()
  assert.equal(captures, 2)
  assert.ok(session.discarded)
})

function windows(answer: (command: string) => string) {
  return new WindowsForeground(() => {}, { ask: async command => answer(command), prepare() {} })
}

test('An unavailable Windows target never types in the window currently on top', async () => {
  for (const fail of ['current', 'capture', 'focus', 'field']) {
    for (const problem of ['timeout', 'busy', 'error helper stopped', 'nonsense']) {
      const probe = windows(command => {
        if (command.split(' ')[0] === fail) {
          if (problem === 'timeout') throw new Error('no answer')
          return problem
        }
        if (command === 'current') return '101'
        if (command === 'capture 101') return '42.101.7'
        return 'ok'
      })
      const run = route(probe)
      const result = await makeDelivery(run.deps)('the transcript', probe.current())
      assert.equal(result.pasted, false, fail + ' ' + problem)
      assert.deepEqual(run.pasted, [])
      assert.deepEqual(run.history, [['the transcript', false]])
      assert.equal(run.clipboard, 'the transcript')
    }
  }
})

test('A machine that refuses the window helper still gets its text pasted', async () => {
  // The real helper, with a PowerShell that ends at once, as under AppLocker.
  const helper = new PowerShellHelper('', 'window helper', () => {}, () =>
    spawn(process.execPath, ['-e', 'console.log("error not allowed"); process.exit(1)']) as ChildProcessWithoutNullStreams)
  const refused = new WindowsForeground(() => {}, helper)
  for (const text of ['first', 'second']) {
    const run = route(refused)
    const result = await makeDelivery(run.deps)(text, refused.current())
    assert.equal(result.pasted, true)
    assert.deepEqual(run.pasted, [text])
    assert.deepEqual(run.history, [[text, true]])
  }
})

test('A window or field change while preparing the clipboard aborts the paste, without taking focus back again', async () => {
  for (const shifted of ['window', 'field', 'unchanged']) {
    let preparing = false
    const probe = windows(command => {
      if (command === 'current') return preparing && shifted === 'window' ? '102' : '101'
      if (command.startsWith('capture')) return preparing && shifted === 'field' ? '42.101.8' : '42.101.7'
      return 'ok'
    })
    const run = route(probe)
    const paste = run.deps.paste
    run.deps.paste = async (...args) => { preparing = true; return paste(...args) }
    const result = await makeDelivery(run.deps)('the transcript', probe.current())
    assert.equal(result.pasted, shifted === 'unchanged', shifted)
    assert.deepEqual(run.pasted, shifted === 'unchanged' ? ['the transcript'] : [])
    assert.deepEqual(run.history, [['the transcript', shifted === 'unchanged']])
    assert.equal(run.clipboard, 'the transcript')
  }
})

test('A window-only Windows terminal, X11 terminal and Wayland retain their supported routes', async () => {
  const terminal = windows(command => command === 'current' ? '101' : command.startsWith('capture') ? 'none' : 'ok')
  const x = new X11Foreground(async (_cmd, args) => args.includes('WM_CLASS') ? '"xterm"' : 'window id # 0x123')
  const wayland = { current: async () => null, restore: async () => false, isTerminal: async () => false }
  for (const platform of [terminal, x, wayland]) {
    const run = route(platform)
    await makeDelivery(run.deps)('the transcript', platform.current())
    assert.deepEqual(run.pasted, [platform === x ? 'terminal the transcript' : 'the transcript'])
  }
})

test('Rapid dictations do not overwrite a slow paste or change its target while it is still pending', async () => {
  const targets: string[] = [], delays: number[] = []
  const run = route({ restore: async id => { targets.push(id); return true }, isTerminal: async () => false })
  const first = deferred(), second = deferred()
  run.deps.sleep = async ms => {
    delays.push(ms)
    return delays.length === 1 ? first.promise : second.promise
  }
  const deliver = makeDelivery(run.deps)
  const a = deliver('draft A', Promise.resolve('first'))
  const b = deliver('draft B', Promise.resolve('second'))
  await flush()
  assert.equal(delays.length, 1)
  first.resolve()
  await a; await flush()
  assert.deepEqual(targets, ['first'])
  assert.deepEqual(run.pasted, ['draft A'])
  assert.equal(run.clipboard, 'draft A')
  assert.ok(delays[1] > 2000, 'leave the clipboard intact for a delayed reader')
  second.resolve()
  await b
  assert.deepEqual(targets, ['first', 'second'])
  assert.deepEqual(run.pasted, ['draft A', 'draft B'])
})

test('Spoken line breaks are text, whitespace from the provider remains a retryable failure', async () => {
  for (const [raw, wanted] of [
    ['New line.', '\n'], ['New paragraph.', '\n\n'], ['Neue Zeile.', '\n'], ['Neuer Absatz.', '\n\n'],
    ['New line, new paragraph.', '\n\n\n'], ['Zeilenwechsel.', '\n'], ['  \n\t', ''], ['', ''],
  ]) {
    const mic = new FakeSource('voice')
    const delivered: string[] = []
    const session = new Session({
      makeSource: () => mic, hasSpeech: () => true, triggerMode: () => 'tap',
      transcribe: async () => raw, missing: () => null, endpointMissing: () => false,
      replacements: () => [...standardReplacements('en'), ...standardReplacements('de'), replacement('Zeilenwechsel', '\n')],
      deliver: async text => { delivered.push(text); return { pasted: true } },
    })
    try {
      session.press(); await flush(); mic.say(); session.press(); await flush()
      if (wanted) {
        assert.deepEqual(delivered, [wanted], raw)
        assert.equal(session.phase.kind, 'idle')
      } else {
        assert.deepEqual(delivered, [])
        assert.deepEqual(session.phase, { kind: 'failed', message: 'Not understood', canRetry: true })
      }
    } finally { session.dispose() }
  }
})
