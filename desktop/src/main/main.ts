import { app, BrowserWindow, clipboard, globalShortcut, ipcMain, Menu, nativeImage, net, Notification, session as electronSession, shell, Tray } from 'electron'
import fs from 'node:fs'
import http from 'node:http'
import os from 'node:os'
import path from 'node:path'
import { de, setLanguage } from '../core/language'
import { historyIssueText, type HistoryPersistenceResult } from '../core/history'
import { isCleanupLevel, levelChange, trySample } from '../core/cleanup'
import { chosenModel, cleanupBase, cleanupProviders, defaultCleanupProvider, isCleanupProvider, type CleanupProviderId } from '../core/cleanupProviders'
import { transcribeLong, type HeardPieces } from '../core/longRecording'
import { Session, type AudioSource } from '../core/session'
import { keyPages, longestRequest, needsKey, providers, settingsIdentity, transcribe, type Provider } from '../core/transcriber'
import { localModelIds, offeredModels, toldLanguage } from '../core/localModels'
import { DoubleTap } from '../core/trigger'
import { decodeWAV, encodeWAV, resample } from '../core/wav'
import { Doc } from '../core/doc'
import { CardWindow } from './card'
import { startKeyboard, type Keyboard } from './keyboard'
import { makeDelivery } from './delivery'
import { deliver, isWayland, leaveOnClipboard } from './paste'
import { FileSource, MicHub, MicRecorder } from './recorder'
import { RecordingFiles } from './recordings'
import { savedTitle, savedWhy } from '../core/status'
import { Store } from './store'
import { MediaPause, systemPlayers } from './media'
import { makeManualFetch } from './manualFetch'
import { fetchWithinOrigin } from '../core/redirect'
import { ModelLists } from './modelLists'
import { LocalModels } from './local'
import { GermanErrors } from './localBenchmarks'
import { machineName } from './localFiles'
import { SpeedTests } from './speedTests'
import { foreground } from './foreground'
import { Cleaner, cleanupState, cleanupTryState, cleanupView, type CleanupRun, type CleanupSettings } from './cleanup'
import { nativeClipboardText, flushHandback } from './clipboardHandback'
import { releaseAsset, type UpdateFetch } from '../core/updates'
import { Updates } from './updates'
import { LogFile } from './logFile'
import { diagnosticsLines, keyShort, shortcutWords, startedBy, trayTooltip, type Diagnostics, type KeyState } from '../core/status'

/**
 * satz for Windows and Linux. Double-tap right Ctrl, talk, double-tap again:
 * the text goes where you were typing. The Mac app's behaviour, rebuilt on
 * Electron so one codebase serves both.
 */
const args = process.argv.slice(1)
const flag = (name: string) => { const i = args.indexOf(name); return i >= 0 ? args[i + 1] : undefined }
const testAudio = flag('--test-audio')?.split(path.delimiter === ';' ? ';' : ':').filter(Boolean) ?? []
const devPort = flag('--dev-control')
const testMode = devPort !== undefined
const testModelsDir = flag('--models-dir')
const realPasteInTest = args.includes('--test-paste')
/** Test mode cleans up only through a stand-in server on this computer unless a test asks for the real thing. */
const realCleanupInTest = args.includes('--test-cleanup-remote')
/** A provider's name, as the settings page sends it. */
const isProvider = (value: unknown): value is Provider => typeof value === 'string' && Object.hasOwn(providers, value)

if (process.platform === 'linux' && !process.env.SATZ_NATIVE_WAYLAND) {
  // Under Wayland a window cannot keep itself on top or place itself; through
  // XWayland it can.
  app.commandLine.appendSwitch('ozone-platform', 'x11')
}

/**
 * Second starts that came before satz was ready for them ("satz --toggle"
 * from a mouse button while satz was still starting at login): handled once
 * it is. Listened for from the first moment: an event without a listener is
 * dropped, and the toggle with it.
 */
const earlyStarts: string[][] = []
let secondStart = (argv: string[]) => { earlyStarts.push(argv) }

// One satz at a time; a second start passes its command to the first.
if (testModelsDir !== undefined && !testMode) {
  // Half a test setup: it would run as the user's own satz on a folder of its own. The Mac refuses it too.
  console.error('satz: --models-dir is for test mode and needs --dev-control')
  app.exit(2)
} else if (!app.requestSingleInstanceLock({ argv: args })) {
  app.quit()
} else {
  app.on('second-instance', (_e, argv) => secondStart(argv))
  app.whenReady().then(start)
}

// Made on the first line: satz's folder is known only once the app's name is.
let logFile: LogFile | null = null
function log(message: string) {
  const line = `${new Date().toISOString()} ${message}`
  console.log(line)
  logFile ??= new LogFile(path.join(app.getPath('userData'), 'satz.log'), path.join(os.tmpdir(), 'satz.log'))
  logFile.write(line)
}

async function start() {
  app.setAppUserModelId('plus.dpa.satz')
  const store = new Store(log)
  // Before anything that may ask for the tray to be drawn (refreshTray): read before its line, it stopped the start.
  let trayMade = false
  setLanguage(store.prefs.language)
  // Requests that carry a key: Electron's network stack, but a redirect is handed back to be judged, not followed (manualFetch.ts).
  const manualFetch = makeManualFetch(options => net.request(options))
  log(`satz ${app.getVersion()} on ${process.platform} ${process.arch}, ${isWayland() ? 'Wayland' : 'X11/Windows'}${testMode ? ', test mode' : ''}`)
  // Which account and folder this satz runs with, and how it was started: a
  // satz that found no key at login and one started by hand that did can be
  // told apart in the log. A name and a folder, never a key.
  const started = startedBy(args)
  log(`started ${started === 'hand' ? 'by hand' : started === 'login' ? 'at login' : `by --${started}`} as ${safeUser()}, data in ${store.folder}`)

  electronSession.defaultSession.setPermissionRequestHandler((_wc, permission, callback) => callback(permission === 'media'))
  electronSession.defaultSession.setPermissionCheckHandler((_wc, permission) => permission === 'media')

  const card = new CardWindow(() => store.prefs.cardSpot, spot => store.update({ cardSpot: spot }))

  // The microphone, recorded in the card window.
  let recordingRequest = 0
  const pending = new Map<number, { resolve: () => void; reject: (e: Error) => void }>()
  // The card records. Asked before its page was ready, the request went
  // nowhere and the microphone stayed "opening" until satz restarted.
  let cardReady = () => {}
  const cardIsReady = new Promise<void>(resolve => { cardReady = resolve })
  ipcMain.once('card:ready', () => cardReady())
  const hub = new MicHub({
    start: () => new Promise((resolve, reject) => {
      const id = ++recordingRequest
      // An answer that never comes fails the start instead of hanging it.
      const timer = setTimeout(() => { if (pending.delete(id)) reject(new Error(de('Das Mikrofon antwortet nicht.', 'The microphone does not answer.'))) }, 15_000)
      pending.set(id, { resolve: () => { clearTimeout(timer); resolve() }, reject: error => { clearTimeout(timer); reject(error) } })
      // Only while still asked for: a request that timed out before the card
      // was ready had been told to stop, and starting it then left the
      // microphone open with nobody recording.
      void cardIsReady.then(() => { if (pending.has(id)) card.send('rec:start', id) })
    }),
    stop: () => card.send('rec:stop', null),
  })
  ipcMain.on('rec:started', (_e, id: number, error?: string) => {
    const waiting = pending.get(id)
    pending.delete(id)
    if (!waiting) return
    if (error) waiting.reject(new Error(error))
    else waiting.resolve()
  })
  ipcMain.on('rec:chunk', (_e, chunk: Float32Array) => hub.push(chunk))
  // The card's microphone went away by itself. Told with the start it last
  // answered: a loss that arrives after a new microphone was asked for is the
  // old one's, and the new recording goes on.
  ipcMain.on('rec:lost', (_e, id: number) => { if (id === recordingRequest) hub.lost() })

  const delivered: string[] = []
  // The window the text is for: noted on start and on Restore from the tray.
  const windows = foreground(log)
  let target: Promise<string | null> = Promise.resolve(null)

  // The models on this computer, for the provider "Lokal".
  // On Windows not in the roaming profile: a gigabyte synced at every sign-in.
  // A model already downloaded to the old place there is used where it is.
  // In test mode --models-dir puts them elsewhere. Without it a test uses the
  // user's models but never changes them: no download, no delete (the Mac's
  // test copy is the same).
  const roaming = path.join(app.getPath('userData'), 'models', 'local')
  const modelsDir = testModelsDir || (process.platform === 'win32' && process.env.LOCALAPPDATA && !fs.existsSync(roaming)
    ? path.join(process.env.LOCALAPPDATA, 'satz', 'models', 'local') : roaming)
  const canChangeModels = !testMode || !!testModelsDir
  // The tray says whether the model in use is ready, so it follows the downloads too.
  const local = new LocalModels(modelsDir, log, () => { tellWindow('local:changed'); refreshTray() }, app.getVersion(), { canChangeFiles: canChangeModels })
  const localModel = () => store.prefs.models.local || providers.local.defaultModel
  /** What this system can run: no sherpa-onnx models on Windows on ARM. */
  const offered = offeredModels(process.platform, process.arch)
  /** The ids Settings may download, measure or remove: the list's, and the one in use. */
  const isListed = (id: unknown): id is string => typeof id === 'string' && localModelIds(localModel(), offered).includes(id)
  /** A provider's key file as the card, the tray and Settings say it. */
  function keyState(provider: Provider = store.prefs.provider): KeyState {
    return store.keyRead(provider).problem ?? { kind: 'saved' }
  }
  /** What keeps the provider from working, in two or three words; null when it is ready. */
  function missing(): string | null {
    if (needsKey(store.prefs.provider)) return keyShort(keyState(), store.prefs.language)
    const state = local.state(localModel()).kind
    if (state === 'ready') return null
    return state === 'downloading' || state === 'preparing' ? de('Modell lädt noch', 'Model still loading') : de('Modell fehlt', 'Model missing')
  }
  let keyboard: Keyboard | null = null
  let quitting = false

  // Test mode runs in the test VMs; the history shows what it heard.
  const deliverInto = makeDelivery({
    records: testMode && !realPasteInTest,
    windows,
    paste: deliver,
    keyTap: terminal => {
      if (!keyboard) throw new Error('keyboard unavailable')
      keyboard.paste(terminal)
    },
    writeClipboard: leaveOnClipboard,
    keepsOnClipboard: () => store.prefs.keepsOnClipboard,
    addHistory: (text, pasted, cleanup) => store.addHistory(text, pasted, cleanup),
    delivered: text => { delivered.push(text); historyChanged() },
    log,
  })

  // Cleanup: where it goes until the user picks a place, and what it goes by.
  const cleanupInUse = (): CleanupProviderId => store.prefs.cleanupProvider ?? defaultCleanupProvider(store.prefs.provider)
  const cleanupSettings = (provider = cleanupInUse()): CleanupSettings => ({
    provider,
    model: store.prefs.cleanupModels?.[provider] ?? '',
    address: store.prefs.cleanupAddresses?.[provider] ?? '',
    level: store.prefs.cleanupLevel,
    customPrompt: store.prefs.cleanupPrompt,
    // The user's words; the replacements' phrases are for the transcription.
    vocabulary: store.prefs.words,
  })
  const cleaner = new Cleaner({
    dir: app.getPath('userData'),
    settings: cleanupSettings,
    readAccount: account => store.readAccount(account),
    // Keys travel with these too: same-origin redirects only, like the transcription (core/redirect.ts).
    fetcher: ((url: string, init?: RequestInit) => fetchWithinOrigin(manualFetch, url, (init ?? {}) as never)) as never,
    log,
    changed: () => tellWindow('models:changed'),
    onlyThisComputer: testMode && !realCleanupInTest,
  })
  // "Ausprobieren" under way (a second click cancels it), and the last one's outcome for the test mode's state.
  let tryRun: AbortController | null = null
  let lastTry: CleanupRun | null = null
  /** The cleanup provider Settings shows while it is not the one in use (looking is not switching); null: the one in use. */
  let cleanupLooking: CleanupProviderId | null = null
  let cleanupShowsInUse = false

  // What was said and has no text yet, on disk. On Windows not in the roaming
  // profile, like the models: half an hour of talking is 57 MB.
  const recordings = new RecordingFiles(
    path.join(process.platform === 'win32' && process.env.LOCALAPPDATA && !testMode ? path.join(process.env.LOCALAPPDATA, 'satz') : app.getPath('userData'), 'recordings'),
    log, () => { refreshTray(); tellWindow('history:changed') })

  /** Whole, or in pieces past what the provider takes in one request. */
  function transcribeInCloud(samples: Float32Array, signal: AbortSignal, heard: HeardPieces, progress: (done: number, of: number) => void) {
    const settings = store.transcriberSettings(), key = store.readKey() ?? ''
    return transcribeLong(samples, {
      ask: (piece, sharing) => transcribe({ ...settings, sharing }, encodeWAV(piece), key, manualFetch, signal),
      longest: longestRequest(settings.provider), identity: settingsIdentity(settings), heard, progress, signal,
    })
  }

  const session = new Session({
    recordings,
    // In test mode silence once the files run out: a test never records the room.
    makeSource: (): AudioSource => (testMode && flag('--test-audio') !== undefined ? new FileSource(testAudio.shift() ?? null) : new MicRecorder(hub)),
    // `signal`: thrown away, so the upload and its retries stop, and a local
    // model skips what of it is still queued.
    transcribe: (samples, signal, heard, progress) => store.prefs.provider === 'local'
      ? local.transcribe(samples, localModel(), store.transcriberSettings().vocabulary, store.spokenLanguage, toldLanguage(localModel(), store.prefs.toldLanguage, store.spokenLanguage), signal)
      // Electron's network stack: the system proxy and certificate store, which Node's ignores.
      : transcribeInCloud(samples, signal, heard, progress),
    replacements: () => store.activeReplacements,
    // Said in the log too: a dictation refused for a missing key left no line there.
    missing: () => { const why = missing(); if (why) log(`dictation not started: ${why}`); return why },
    endpointMissing: () => store.endpointMissing,
    triggerMode: () => store.prefs.triggerMode,
    log,
    // The window this dictation started in goes along with its text, read
    // now: the next dictation replaces `target` while this one is pasted.
    // `cleanup` is there when the dictation went through the model: the state then shows that run, else none.
    deliver: (text, cleanup) => { cleaner.delivered(cleanup !== undefined); return deliverInto(text, target, cleanup) },
    cleansText: () => store.prefs.cleansText,
    // `signal`: thrown away while cleaning up, so the request stops and its late answer is no measurement.
    cleanup: async (text, signal) => { const run = await cleaner.run(text, { signal }); return { text: run.text, outcome: run.outcome } },
  })

  // The speed of a local model, measured on this computer with a 10 s public
  // domain clip (assets/speedtest.txt): right after its download and when
  // asked, once no dictation is under way (speedTests.ts says why).
  const speedTests = new SpeedTests({
    phase: () => session.phase.kind,
    measure: id => {
      let clip: Float32Array
      try {
        const { samples, sampleRate } = decodeWAV(fs.readFileSync(path.join(__dirname, '..', 'assets', 'speedtest.wav')))
        clip = resample(samples, sampleRate)
      } catch (error) { log(`local: no speed test clip (${(error as Error).message})`); return Promise.resolve('failed' as const) }
      return local.measure(id, clip, store.transcriberSettings().vocabulary, store.spokenLanguage, toldLanguage(id, store.prefs.toldLanguage, store.spokenLanguage))
    },
    inUse: localModel,
    isReady: id => local.isReady(id),
    use: id => store.update({ models: { ...store.prefs.models, local: id } }),
    localChosen: () => store.prefs.provider === 'local',
    warmUp: id => local.warmUp(id),
    log,
  })
  local.onArrived = id => speedTests.arrived(id)

  let pushQueued = false
  let editAcknowledged = 0
  const pushState = () => {
    if (pushQueued) return
    pushQueued = true
    setTimeout(() => {
      pushQueued = false
      const canEdit = session.canEdit && store.prefs.showsText
      card.allowEditing(canEdit)
      card.send('card:state', {
        phase: session.phase,
        runs: session.doc.runs(),
        levels: session.levels,
        showsText: store.prefs.showsText,
        hasRealText: session.hasRealText,
        bright: session.breathBright,
        language: store.prefs.language,
        canEdit,
        editingSession: session.editingSession,
        editAcknowledged,
        progress: session.progress,
        writingSaved: session.isWritingSaved,
      })
    }, 16)
  }
  // The tray follows the phase too: "Restore discarded" appears right after
  // a discard and goes after Undo, not only when the card closes.
  let lastPhase = session.phase.kind
  session.onChange = () => {
    pushState()
    speedTests.sessionChanged()
    if (session.phase.kind !== lastPhase) {
      lastPhase = session.phase.kind
      refreshTray()
      // Its Transcribe buttons wait while a dictation is under way.
      if (recordings.saved.length > 0) tellWindow('history:changed')
      takeEscape(['starting', 'listening'].includes(lastPhase))
    }
  }
  // Never in test mode, where it would pause the user's music, unless a test asks.
  const mediaPause = new MediaPause(systemPlayers(log), () => store.prefs.pausesMedia && (!testMode || args.includes('--test-media')), log)
  session.onOpen = () => { card.show(); pushState() }
  session.onRecord = () => mediaPause.dictationStarted()
  session.onBegin = () => { target = windows.current() }
  windows.prepare()
  session.onClose = () => { card.hide(); refreshTray(); mediaPause.dictationEnded() }

  ipcMain.on('card:ready', () => { editAcknowledged = 0; pushState() })
  ipcMain.on('card:edit', (event, edit: { session: number; sequence: number; before: string; text: string; caret: number }) => {
    if (event.sender !== card.window.webContents || !edit || !Number.isSafeInteger(edit.sequence) || edit.sequence <= editAcknowledged ||
        typeof edit.before !== 'string' || typeof edit.text !== 'string') return
    session.editText(edit.session, edit.before, edit.text, edit.caret)
    editAcknowledged = edit.sequence
    pushState()
  })
  ipcMain.on('card:button', (_e, button: string) => {
    switch (button) {
      case 'mic': session.toggleMicrophone(); break
      case 'eye': store.update({ showsText: !store.prefs.showsText }); pushState(); break
      case 'close': session.discard(); break
      case 'undo': session.undoDiscard(); break
      case 'retry': session.retry(); break
      case 'restore': session.restoreLast(); break
    }
  })
  ipcMain.on('card:caret', (_e, offset: number) => session.userMovedCaret(offset))

  // The shortcut: right Ctrl twice; Escape discards while recording.
  // Escape discards while recording. The keyboard hook only listens, so the
  // key also reached the app the user was typing in. While satz records it
  // is taken as a global shortcut instead, which keeps it from that app.
  // Not under Wayland, where such a shortcut never fires for native apps.
  let escapeTaken = false
  function takeEscape(take: boolean) {
    if (isWayland() || take === escapeTaken) return
    if (take) escapeTaken = globalShortcut.register('Escape', () => session.discard())
    else { globalShortcut.unregister('Escape'); escapeTaken = false }
  }
  const doubleTap = new DoubleTap(() => session.press(), () => session.release())
  keyboard = await startKeyboard({
    trigger: down => {
      if (quitting) return
      if (down) doubleTap.keyDown(true)
      else doubleTap.keyUp(true)
    },
    other: () => doubleTap.keyDown(false),
    // Where Escape could not be taken as a shortcut (Wayland), and Escape
    // with right Ctrl held (hold mode), which the plain shortcut does not see.
    escape: withTrigger => { if ((!escapeTaken || withTrigger) && ['starting', 'listening'].includes(session.phase.kind)) session.discard() },
    log,
  })
  log(`shortcut: ${keyboard.description}`)

  // Tray. Its tooltip and first line say whether satz is ready: before, a
  // missing key showed only after the shortcut, on the card.
  const iconPath = path.join(__dirname, '..', 'assets', process.platform === 'win32' ? 'tray.png' : 'tray.png')
  const tray = new Tray(nativeImage.createFromPath(iconPath))
  trayMade = true
  function refreshTray() {
    // Asked before the tray exists (a model's state at the start): it is drawn once it does.
    if (!trayMade) return
    const problem = missing() ?? (store.endpointMissing ? de('Adresse fehlt', 'Address missing') : null)
    tray.setToolTip(trayTooltip(app.getVersion(), problem, shortcutWords(keyboard?.shortcutWorks ?? false, store.prefs.language), store.prefs.language))
    const recent: Electron.MenuItemConstructorOptions[] = store.history.slice(0, 4).map(entry => ({
      label: entry.text.length > 60 ? entry.text.slice(0, 57) + '…' : entry.text,
      click: () => { clipboard.writeText(nativeClipboardText(entry.text)) },
    }))
    const menu = Menu.buildFromTemplate([
      ...(problem ? [{ label: de(`Nicht bereit: ${problem}`, `Not ready: ${problem}`), click: openSettings }, { type: 'separator' as const }] : []),
      ...(store.persistenceIssue ? [{ label: historyIssueText(store.persistenceIssue, store.prefs.language).title, enabled: false }, { type: 'separator' as const }] : []),
      ...(recordings.waiting.length ? [
        { label: de('Noch nicht transkribiert', 'Not transcribed yet'), enabled: false },
        ...recordings.waiting.slice(0, 4).map(saved => ({
          label: de(`${savedTitle(saved, 'de')} transkribieren (${savedWhy(saved, 'de')})`, `Transcribe ${savedTitle(saved, 'en')} (${savedWhy(saved, 'en')})`),
          enabled: session.canRestore, click: () => { void session.open(saved.id) },
        })),
        { type: 'separator' as const },
      ] : []),
      ...(recent.length ? [{ label: de('Zuletzt (klicken zum Kopieren)', 'Recent (click to copy)'), enabled: false }, ...recent] : []),
      { label: de(`Ganzer Verlauf (${store.history.length})…`, `All history (${store.history.length})…`), click: openHistory },
      { type: 'separator' as const },
      // The last one nothing was heard in; the others are in the history.
      ...(session.canRestore ? recordings.saved.filter(s => s.draft.closed).slice(0, 1).map(saved => (
        { label: de(`${savedTitle(saved, 'de')} transkribieren (${savedWhy(saved, 'de')})`, `Transcribe ${savedTitle(saved, 'en')} (${savedWhy(saved, 'en')})`), click: () => { void session.open(saved.id) } })) : []),
      ...(session.discarded && session.canRestore ? [{ label: de('Verworfenes zurückholen', 'Restore discarded'), click: () => session.restoreLast() }, { type: 'separator' as const }] : []),
      { label: de('Einstellungen…', 'Settings…'), click: openSettings },
      { label: de('Nach Updates suchen…', 'Check for updates…'), click: () => openWindow('history', true) },
      { label: de('Beenden', 'Quit'), click: () => app.quit() },
    ])
    tray.setContextMenu(menu)
  }
  tray.on('click', () => tray.popUpContextMenu())
  refreshTray()

  // One window, two pages: History (what opening satz again shows) and
  // Settings. Two windows for them meant a second one beside the first.
  let mainWindow: BrowserWindow | null = null
  const updateAsset = releaseAsset(process.platform, process.arch, fs.existsSync('/etc/debian_version') ? 'deb' : 'tar.gz')
  // Test copies use a sealed fixture, never the live CDN or the user's browser.
  const updateFetch: UpdateFetch = testMode ? async () => {
    if (flag('--test-update') === 'offline') throw new Error('offline fixture')
    return new Response(JSON.stringify({ version: flag('--test-update') === 'newer' ? 'v99.0.0' : app.getVersion(), files: { [updateAsset ?? '']: 1 } }))
  } : (url, init) => net.fetch(url, init)
  const updates = new Updates(app.getVersion(), updateAsset, updateFetch, () => tellWindow('updates:changed'))
  function openWindow(page: 'history' | 'settings', checkForUpdates = false) {
    void updates.open(checkForUpdates)
    if (mainWindow && !mainWindow.isDestroyed()) {
      mainWindow.webContents.send('window:page', page)
      mainWindow.show(); mainWindow.focus()
      return
    }
    mainWindow = new BrowserWindow({
      width: 580, height: 780, title: 'satz', autoHideMenuBar: true,
      icon: path.join(__dirname, '..', 'assets', 'icon.png'),
      backgroundColor: '#16303C',
      webPreferences: { preload: path.join(__dirname, 'preload.js'), contextIsolation: true, nodeIntegration: false },
    })
    // Its own pages only: a link or file dropped on the window was loaded
    // there, with satz's bridge.
    mainWindow.webContents.on('will-navigate', event => event.preventDefault())
    mainWindow.webContents.setWindowOpenHandler(() => ({ action: 'deny' }))
    mainWindow.loadFile(path.join(__dirname, 'window.html'), { query: { page } })
  }
  // Declared as functions, so the tray built above can name them before this
  // line runs; as constants they stopped satz's start halfway.
  function openHistory() { openWindow('history') }
  function openSettings() { openWindow('settings') }
  /** Settings' "Status": the version and how satz was started, and only where something is wrong, what. */
  function diagnostics(): { folder: string; lines: { text: string; problem: boolean }[] } {
    const facts: Diagnostics = {
      version: app.getVersion(), platform: process.platform, folder: store.folder, startedBy: startedBy(args),
      log: { file: logFile?.primary ?? '', problem: logFile?.problem ?? null, fallback: logFile?.fallback ?? '' },
      preferencesProblem: store.preferencesProblem,
      startBlocked: !testMode && startAtLogin.blocked(),
    }
    return { folder: store.folder, lines: diagnosticsLines(facts, store.prefs.language) }
  }
  function tellWindow(channel: string) {
    if (mainWindow && !mainWindow.isDestroyed()) mainWindow.webContents.send(channel)
  }
  /** The tray and an open window show the change at once. */
  function historyChanged(result?: HistoryPersistenceResult) {
    refreshTray()
    tellWindow('history:changed')
    if (result?.status === 'failed') session.showHistoryWarning(result.issue)
  }
  ipcMain.handle('history:get', () => ({ entries: store.history, limit: store.prefs.historyLimit, language: store.prefs.language, persistenceIssue: store.persistenceIssue,
    recordings: recordings.saved.map(saved => ({ id: saved.id, title: savedTitle(saved, store.prefs.language), why: savedWhy(saved, store.prefs.language), text: Doc.fromRuns(saved.draft.runs).plain() })),
    canTranscribe: session.canRestore }))
  ipcMain.handle('recordings:transcribe', (_e, id: unknown) => { if (typeof id === 'string') void session.open(id) })
  /** The folder of one in the list, never a path the page names. */
  const savedFolder = (id: unknown) => { const saved = recordings.saved.find(s => s.id === id); return saved && recordings.folderOf(saved.id) }
  // Into the Trash, not deleted: half an hour of talking is one slip of the hand away from the button beside it.
  async function trashRecordings(folders: (string | undefined)[]) {
    for (const folder of folders) {
      try { if (folder) await shell.trashItem(folder) } catch (error) { log(`recording not moved to the Trash: ${(error as Error).message}`) }
    }
    recordings.refresh()
  }
  // 0.5.0 and 0.5.1 kept what the user had cancelled as well. Into the Trash, because the card had said "Recording saved".
  if (recordings.cancelled.length) void trashRecordings(recordings.cancelled.map(s => recordings.folderOf(s.id)))
  ipcMain.handle('recordings:trash', (_e, id: unknown) => trashRecordings([savedFolder(id)]))
  ipcMain.handle('recordings:trash-all', () => trashRecordings(recordings.saved.map(s => recordings.folderOf(s.id))))
  ipcMain.handle('recordings:show', (_e, id: unknown) => { const folder = savedFolder(id); if (folder) shell.showItemInFolder(path.join(folder, 'dictation.json')) })
  ipcMain.handle('history:remove', (_e, id: string) => { const result = store.removeHistory(id); historyChanged(result); return result })
  ipcMain.handle('history:copy', (_e, text: string) => { clipboard.writeText(nativeClipboardText(text)) })
  ipcMain.handle('history:set-limit', (_e, limit: number) => { const result = store.setHistoryLimit(limit); historyChanged(result); return result })
  ipcMain.handle('history:open-settings', () => openSettings())
  ipcMain.handle('history:open', () => openHistory())
  ipcMain.handle('updates:get', () => updates.state)
  ipcMain.handle('updates:check', async () => { await updates.check(true); return updates.state })
  ipcMain.handle('updates:download', async () => {
    const url = updates.downloadURL
    if (!url) return false
    if (testMode) { log(`dev: would open ${url}`); return true }
    try { await shell.openExternal(url); return true } catch { return false }
  })

  // The model menu: the provider's live list, the shipped one until it arrives.
  const modelLists = new ModelLists(app.getPath('userData'), provider => store.readKey(provider), log, () => tellWindow('models:changed'), manualFetch)
  const germanErrors = new GermanErrors(app.getPath('userData'), log, () => tellWindow('local:changed'), net.fetch as never)
  /**
   * `shown`: the provider the settings page shows, which may not be the one
   * in use (core/browse.ts). Its key and model list are what the page gets;
   * nothing here switches dictations to it.
   */
  ipcMain.handle('settings:get', (_e, asked: unknown, askedCleanup: unknown) => {
    const shown = isProvider(asked) ? asked : store.prefs.provider
    modelLists.refresh(shown)
    if (shown === 'local') germanErrors.refresh()
    // The cleanup provider the page shows, which need not be the one in use either.
    const cleanupInUseNow = cleanupInUse()
    // The test mode's `cleanup-provider` switches and shows the new one: the page follows once, whatever it looked at.
    const cleanupShown = cleanupShowsInUse ? cleanupInUseNow : isCleanupProvider(askedCleanup) ? askedCleanup : cleanupInUseNow
    cleanupShowsInUse = false
    // For the test mode's `cleanup-model` and `cleanup-address`, which act on the provider the page shows.
    cleanupLooking = cleanupShown === cleanupInUseNow ? null : cleanupShown
    const cleanupKey = (provider: CleanupProviderId) => { const account = cleanupProviders[provider].account; return account ? store.readAccount(account) !== null : false }
    const viewOf = (provider: CleanupProviderId) => { const s = cleanupSettings(provider); return cleanupView(cleaner, provider, s.model, s.address) }
    return {
      cleanup: {
        inUse: cleanupInUseNow,
        shown: cleanupShown,
        hasKey: cleanupKey(cleanupShown),
        inUseHasKey: cleanupKey(cleanupInUseNow),
        ...viewOf(cleanupShown),
        inUseInstalled: cleanupShown === cleanupInUseNow ? undefined : viewOf(cleanupInUseNow).installed,
      },
      prefs: store.prefs,
      shown,
      hasKey: store.hasKey(shown),
      // Why there is none, for the line under the key field: a file that could not be read is not fixed by typing the key.
      keyState: needsKey(shown) ? keyState(shown) : { kind: 'saved' },
      diagnostics: diagnostics(),
      keyboard: keyboard?.description,
      shortcutWorks: keyboard?.shortcutWorks ?? true,
      wayland: isWayland(),
      platform: process.platform,
      history: store.history,
      startAtLogin: startAtLogin.get(),
      spokenLanguage: store.spokenLanguage,
      models: modelLists.get(shown),
      local: {
        inUse: localModel(),
        models: localModelIds(localModel(), offered).map(id => ({ id, state: local.state(id), measuring: local.isMeasuring(id) || speedTests.isWaiting(id), speed: local.speed(id) })),
        germanErrors: germanErrors.get(),
        machine: machineName(),
        version: app.getVersion(),
      },
    }
  })
  // LocalModels refuses by itself when the folder is not ours to change; the
  // dev-control commands below go through it too.
  ipcMain.handle('local:download', (_e, id: unknown) => { if (isListed(id)) local.download(id) })
  ipcMain.handle('local:cancel', (_e, id: unknown) => { if (isListed(id)) local.cancel(id) })
  ipcMain.handle('local:measure', (_e, id: unknown) => { if (isListed(id)) speedTests.request(id) })
  ipcMain.handle('local:remove', (_e, id: unknown) => isListed(id) ? local.remove(id, folder => shell.trashItem(folder)) : undefined)
  ipcMain.handle('settings:update', (_e, change) => {
    // Names the page sends are checked: an unknown one would fail every cleanup.
    if (change && typeof change === 'object') {
      if ('cleanupProvider' in change && change.cleanupProvider !== null && !isCleanupProvider(change.cleanupProvider)) delete change.cleanupProvider
      if ('cleanupLevel' in change && !isCleanupLevel(change.cleanupLevel)) delete change.cleanupLevel
    }
    store.update(change)
    // A loaded model is a gigabyte of memory: there only while "Lokal" is chosen.
    if ('provider' in change || 'models' in change) {
      if (store.prefs.provider === 'local') local.warmUp(localModel())
      else void local.unload()
    }
    if (change.pausesMedia) mediaPause.prepare()
    refreshTray()
    return store.prefs
  })
  // A second Quit must not skip the wait for already finished dictations.
  // Keep the keyboard sender alive until the last pending paste is out.
  let readyToQuit = false
  app.on('before-quit', event => {
    if (readyToQuit) return
    event.preventDefault()
    if (quitting) return
    quitting = true
    // Quit in the middle of a dictation, it is offered at the next start.
    session.quitting()
    void Promise.allSettled([mediaPause.quitting(), deliverInto.drain().finally(flushHandback)]).finally(() => {
      readyToQuit = true
      try { keyboard?.stop() } finally { app.quit() }
    })
  })
  // For the provider shown, which need not be the one in use.
  ipcMain.handle('settings:store-key', (_e, key: string, asked: unknown) => {
    const provider = asked === undefined ? store.prefs.provider : asked
    if (!isProvider(provider) || !needsKey(provider)) return false
    try {
      store.storeKey(key, provider)
    } catch (error) {
      // Why, never the key: the page says so (core/browse.ts, keyRefusal).
      log(`key for ${provider} not saved: ${(error as Error).message}`)
      return false
    }
    refreshTray()
    return store.hasKey(provider)
  })
  // Only the addresses in keyPages, never one the page names: the page asks for a provider.
  ipcMain.handle('settings:open-key-page', (_e, asked: unknown) => {
    const page = isProvider(asked) ? keyPages[asked] : undefined
    if (!page) return false
    // A test must not open the user's browser.
    if (testMode) { log(`dev: would open ${page}`); return true }
    void shell.openExternal(page)
    return true
  })
  // Cleanup's keys go by the provider's account, from the table: a key shared with transcription is the same file.
  ipcMain.handle('cleanup:store-key', (_e, key: unknown, asked: unknown) => {
    const account = isCleanupProvider(asked) ? cleanupProviders[asked].account : null
    if (!account || typeof key !== 'string') return false
    store.storeAccount(account, key)
    return store.readAccount(account) !== null
  })
  ipcMain.handle('cleanup:open-key-page', (_e, asked: unknown) => {
    const page = isCleanupProvider(asked) ? cleanupProviders[asked].keyPage : undefined
    if (!page) return false
    if (testMode) { log(`dev: would open ${page}`); return true }
    void shell.openExternal(page)
    return true
  })
  // "Ausprobieren": the provider shown, with the level and prompt there are, whether cleanup is on or not.
  async function tryCleanup(text: string, provider: CleanupProviderId): Promise<{ run: CleanupRun; cancelled: boolean }> {
    tryRun?.abort()
    const mine = new AbortController()
    tryRun = mine
    // The state says "running" until this one answers, as the Mac's does.
    lastTry = null
    try {
      const run = await cleaner.run(text, { provider, signal: mine.signal, trying: true })
      if (!mine.signal.aborted) lastTry = run
      return { run, cancelled: mine.signal.aborted }
    } finally { if (tryRun === mine) tryRun = null }
  }
  ipcMain.handle('cleanup:try', async (_e, text: unknown, asked: unknown) => {
    if (typeof text !== 'string' || !isCleanupProvider(asked)) return null
    const { run, cancelled } = await tryCleanup(text, asked)
    // The provider and the model that answered, as the run resolved them (Ollama's first installed model is only known here): the page labels the result with these.
    return { outcome: run.outcome, answer: run.answer ?? (run.outcome === 'ok' ? run.text : undefined), rejected: run.rejected, seconds: run.seconds, dollars: run.dollars, cancelled, provider: run.provider, model: run.model }
  })
  ipcMain.handle('cleanup:cancel-try', () => { tryRun?.abort(); tryRun = null })
  ipcMain.handle('settings:clear-history', () => { const result = store.clearHistory(); historyChanged(result); return result })
  ipcMain.handle('settings:start-at-login', (_e, on: boolean) => { startAtLogin.set(on); store.update({ startsAtLogin: on }); return startAtLogin.get() })
  // The file that has the lines: satz's own, or the second one when only that one was written.
  ipcMain.handle('settings:open-log', () => shell.openPath(logFile?.shown ?? path.join(app.getPath('userData'), 'satz.log')))
  ipcMain.handle('settings:open-folder', () => shell.openPath(store.folder))

  // Start at login, on from the first launch; switched off, it stays off.
  // Not while the settings could not be read: the user may have switched it off there.
  if (testMode || store.preferencesProblem) { /* left as it is */ } else if (!store.prefs.startAtLoginDefaulted) {
    startAtLogin.set(true)
    store.update({ startAtLoginDefaulted: true, startsAtLogin: true })
    log(`start at login: ${startAtLogin.get() ? 'on' : 'could not be switched on'}`)
  } else if (store.prefs.startsAtLogin ?? startAtLogin.get()) {
    // Written again on every start, so it follows satz when it moves (an
    // unzipped update in a new folder). Asked of the system, a moved satz on
    // Windows looked switched off, and the old copy kept starting.
    startAtLogin.set(true, true)
  }

  void updates.check()
  if (store.preferencesProblem) {
    // Read again every few seconds for five minutes: the user's settings, not
    // the standard ones, for the rest of the day. Here, after the tray exists.
    let tries = 0
    const retry = setInterval(() => {
      if (!store.retryPreferences() && ++tries < 60) return
      clearInterval(retry)
      refreshTray()
      tellWindow('models:changed')
    }, 5000)
  }
  if (store.prefs.provider === 'local') local.warmUp(localModel())
  if (missing() && !testMode) {
    openSettings()
    new Notification({ title: 'satz', body: needsKey(store.prefs.provider)
      ? keyState().kind === 'unreadable'
        ? de('Der API-Schlüssel ist gespeichert, ließ sich aber nicht lesen. satz versucht es bei jedem Diktat neu.', 'The API key is saved but could not be read. satz tries again with every dictation.')
        : de('Bitte einen API-Schlüssel hinterlegen.', 'Please add an API key.')
      : de('Bitte das Modell in den Einstellungen laden.', 'Please download the model in Settings.') }).show()
  }

  // Started cold by a desktop shortcut ("satz --toggle") or the app menu
  // ("satz --settings"): the same as when satz was already running.
  if (args.includes('--toggle')) void cardIsReady.then(() => session.toggle())
  if (args.includes('--settings')) openSettings()

  // A second start ("satz --toggle", e.g. from a desktop shortcut or a mouse
  // button) acts like the shortcut. Opened from the app menu again, satz shows
  // the history: without it, starting a running tray app looked like nothing
  // happened. Set last, once everything it opens exists; the starts that
  // came while satz was starting are handled now, in order.
  secondStart = argv => {
    if (quitting) return
    if (argv.includes('--toggle')) void cardIsReady.then(() => session.toggle())
    else if (argv.includes('--settings')) openSettings()
    // satz's own entry at login beside one the user made: nothing was asked for.
    else if (argv.includes('--login')) log('started at login a second time; this satz goes on')
    else openHistory()
  }
  for (const argv of earlyStarts.splice(0)) secondStart(argv)

  if (devPort) startDevControl(Number(devPort), session, card, delivered, store, {
    download: id => local.download(id ?? localModel()),
    cancel: id => local.cancel(id ?? localModel()),
    measure: id => speedTests.request(id ?? localModel()),
    state: id => ({ state: local.state(id ?? localModel()), measuring: local.isMeasuring(id ?? localModel()), waiting: speedTests.isWaiting(id ?? localModel()), speed: local.speed(id ?? localModel()), inUse: localModel(), modelsDir }),
  }, {
    // The provider the commands act on: the one Settings shows, else the one in use (the Mac's `shown`).
    shown: () => cleanupLooking ?? cleanupInUse(),
    // `cleanup-provider` sets the one in use and shows it, an open Settings page too.
    use: provider => { store.update({ cleanupProvider: provider }); cleanupLooking = null; cleanupShowsInUse = true; tellWindow('models:changed') },
    try: async () => { const { run } = await tryCleanup(trySample(store.spokenLanguage), cleanupLooking ?? cleanupInUse()); return cleanupTryState(run) },
    state: () => {
      const provider = cleanupInUse()
      const settings = cleanupSettings(provider)
      const base = cleanupBase(provider, settings.address)
      return {
        cleaning: session.phase.kind === 'finishing' && session.phase.cleaning === true,
        cleanup: cleanupState(cleaner.last),
        cleanupSettings: {
          on: store.prefs.cleansText, level: store.prefs.cleanupLevel, provider,
          model: chosenModel(provider, settings.model, base && cleanupProviders[provider].lists ? cleaner.installedAt(provider, base).models : []),
          address: store.prefs.cleanupAddresses?.[provider] ?? (cleanupProviders[provider].addressKind === 'default' ? cleanupProviders[provider].address : ''),
        },
        // Only a running or finished try shows: "running" while one is under way.
        ...(tryRun ? { cleanupTry: 'running' } : lastTry ? { cleanupTry: cleanupTryState(lastTry) } : {}),
      }
    },
  })
}

/** The account satz runs as, for the log; a profile Windows could not load has none. */
function safeUser(): string {
  try { return os.userInfo().username } catch { return 'an account without a name' }
}

/**
 * Windows: the registry's Run key through Electron. Linux: an autostart entry.
 * Both start satz with --login, so the log can tell a start at login from
 * one by hand, and a second start at login opens nothing.
 */
const loginArgs = ['--login']
const startAtLogin = {
  // Where the desktop session looks: XDG_CONFIG_HOME, else ~/.config.
  desktopFile: () => path.join(process.env.XDG_CONFIG_HOME || path.join(os.homedir(), '.config'), 'autostart', 'satz.desktop'),
  get(): boolean {
    if (process.platform === 'linux') return fs.existsSync(this.desktopFile())
    // The entry a satz before 0.4.6 wrote has no --login: it counts too.
    return app.getLoginItemSettings({ args: loginArgs }).openAtLogin || app.getLoginItemSettings().openAtLogin
  },
  /**
   * Windows: satz's entry is there, but switched off in Windows' own list
   * (Settings › Apps › Startup, or Task Manager). The checkbox said "on"
   * while Windows did not start satz.
   */
  blocked(): boolean {
    if (process.platform !== 'win32') return false
    const settings = app.getLoginItemSettings({ args: loginArgs })
    return this.get() && !settings.executableWillLaunchAtLogin
  },
  /**
   * @param keepWindowsChoice the rewrite at every start: Electron switched the
   * entry back on in Windows' own list each time, over the user's choice there.
   * Only the checkbox in Settings switches it on again.
   */
  set(on: boolean, keepWindowsChoice = false) {
    if (process.platform === 'linux') {
      const file = this.desktopFile()
      if (!on) { try { fs.rmSync(file) } catch { /* gone */ } return }
      // The start script, not satz-bin behind it: only the script starts satz
      // the way Linux needs (see build/after-pack.cjs).
      const exec = process.env.APPIMAGE ?? process.execPath.replace(/-bin$/, '')
      fs.mkdirSync(path.dirname(file), { recursive: true })
      fs.writeFileSync(file, `[Desktop Entry]\nType=Application\nName=satz\nExec="${exec}" ${loginArgs.join(' ')}\nX-GNOME-Autostart-enabled=true\n`)
      return
    }
    app.setLoginItemSettings({ openAtLogin: on, args: loginArgs, enabled: !(keepWindowsChoice && this.blocked()) })
  },
}

/**
 * Test mode: commands over HTTP on localhost, as the Mac app's distributed
 * notifications. Finished texts are recorded instead of pasted unless
 * --test-paste is given.
 */
function startDevControl(port: number, session: Session, card: CardWindow, delivered: string[], store: Store,
  local: { download(id?: string): void; cancel(id?: string): void; measure(id?: string): void; state(id?: string): unknown },
  cleanup: { shown(): CleanupProviderId; use(provider: CleanupProviderId): void; try(): Promise<unknown>; state(): Record<string, unknown> }) {
  const server = http.createServer(async (request, response) => {
    const url = new URL(request.url ?? '/', 'http://localhost')
    // The Mac's spelling works too: "cleanup-level:light" as well as "cleanup-level?id=light".
    let asked = url.pathname.slice(1)
    try { asked = decodeURIComponent(asked) } catch { /* kept as sent */ }
    const colon = asked.indexOf(':')
    let command = colon < 0 ? asked : asked.slice(0, colon)
    const argument = colon < 0 ? url.searchParams.get('id') ?? url.searchParams.get('url') ?? '' : asked.slice(colon + 1)
    if (command === 'cleanup' && (argument === 'on' || argument === 'off')) command = `cleanup-${argument}`
    log(`dev: ${asked}${url.search}`)
    let body: unknown = { ok: true }
    switch (command) {
      case 'press': session.press(); break
      case 'release': session.release(); break
      case 'mic': session.toggleMicrophone(); break
      case 'discard': session.discard(); break
      case 'undo': session.undoDiscard(); break
      case 'restore': session.restoreLast(); break
      case 'retry': session.retry(); break
      // The newest recording without a text, as its Transcribe button does.
      case 'transcribe': if (session.deps.recordings instanceof RecordingFiles && session.deps.recordings.saved[0]) void session.open(session.deps.recordings.saved[0].id); break
      case 'eye': store.update({ showsText: !store.prefs.showsText }); break
      case 'caret': session.userMovedCaret(Number(url.searchParams.get('at'))); break
      case 'picture': {
        const image = await card.window.webContents.capturePage()
        const target = url.searchParams.get('path') ?? path.join(os.tmpdir(), 'satz-card.png')
        fs.writeFileSync(target, image.toPNG())
        body = { path: target }
        break
      }
      case 'js':
        try { body = { result: await card.window.webContents.executeJavaScript(url.searchParams.get('code') ?? '') } } catch (error) { body = { error: String(error) } }
        break
      case 'quit': app.quit(); break
      // What a model's buttons do, and the state they lead to (?id=…, else the model in use; start with "provider": "local" in the prefs).
      case 'local-download': local.download(url.searchParams.get('id') ?? undefined); break
      case 'local-cancel': local.cancel(url.searchParams.get('id') ?? undefined); break
      case 'local-measure': local.measure(url.searchParams.get('id') ?? undefined); break
      case 'local': body = local.state(url.searchParams.get('id') ?? undefined); break
      // Cleanup, as Settings would change it: on and off, the level (Eigener Prompt starts with the instructions of the level before, as in Settings),
      // the provider in use (shown at once), the model and address of the provider shown, and "Ausprobieren" with the provider shown.
      // A wrong argument is logged and left alone, as on the Mac.
      case 'cleanup': log('dev: cleanup takes on or off'); break
      case 'cleanup-on': store.update({ cleansText: true }); break
      case 'cleanup-off': store.update({ cleansText: false }); break
      case 'cleanup-level': if (isCleanupLevel(argument)) store.update(levelChange(store.prefs, argument)); else log('dev: unknown cleanup level'); break
      case 'cleanup-provider': if (isCleanupProvider(argument)) cleanup.use(argument); else log('dev: unknown cleanup provider'); break
      case 'cleanup-model': store.update({ cleanupModels: { ...store.prefs.cleanupModels, [cleanup.shown()]: argument.trim() } }); break
      case 'cleanup-address': store.update({ cleanupAddresses: { ...store.prefs.cleanupAddresses, [cleanup.shown()]: argument } }); break
      case 'cleanup-try': body = await cleanup.try(); break
      case 'state':
      default:
        body = {
          phase: session.phase,
          text: session.plainText().trim(),
          raw: session.doc.text(),
          sending: session.inFlight,
          delivered,
          window: card.window.getBounds(),
          visible: card.window.isVisible(),
          discarded: session.discarded?.preview ?? null,
          progress: session.progress,
          recordings: session.deps.recordings instanceof RecordingFiles ? session.deps.recordings.saved.map(s => ({ seconds: s.seconds, failure: s.draft.failure ?? null })) : [],
          historyPersistenceIssue: store.persistenceIssue,
          ...cleanup.state(),
        }
    }
    response.setHeader('Content-Type', 'application/json')
    response.end(JSON.stringify(body))
  })
  server.listen(port, '127.0.0.1', () => log(`dev control on 127.0.0.1:${port}`))
}
