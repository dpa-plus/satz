#!/usr/bin/env python3
"""Dictates with a real satz and really pastes, into windows of its own.

    python3 scripts/e2e/paste.py [--only editable,rich] <satz executable, or electron and the desktop folder>

Before every release, on the Mac, Windows and Linux (CI runs the last two).
The unit tests stand in for the other app, and missed that 0.5.0 warned after
every dictation into an app that shows no text field to others.

For each kind of text field: two dictations right after each other must both
arrive, once each; no message may stay on the card; satz must be ready for the
next one soon; and what was on the clipboard must be back. It takes the
keyboard for about a minute: do not type meanwhile.

`--no-helper` hides PowerShell from satz on Windows, as company PCs do that
block its scripts: the text must be pasted there all the same.

`--cancel` checks what stays on the disk instead: nothing of a dictation the
user cancels, all of one the provider refuses. It needs no keyboard.

The transcription comes from a stand-in on this machine: no key, no cost.
"""
import argparse, http.server, json, os, pathlib, platform, shutil, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request, uuid

ROOT = pathlib.Path(__file__).resolve().parents[2]
MAC, WINDOWS = platform.system() == "Darwin", platform.system() == "Windows"
SATZ_PORT, TARGET_PORT = 48791, 48792
# From the second press to the words in the field, and to satz being ready.
ARRIVES, READY = 4, 1.5

options = argparse.ArgumentParser()
options.add_argument("satz", nargs="+")
options.add_argument("--only", default="")
options.add_argument("--no-helper", action="store_true")
options.add_argument("--cancel", action="store_true")
options = options.parse_args()

work = pathlib.Path(tempfile.mkdtemp(prefix="satz-paste-")).resolve()
log = open(work / "satz.log", "w")
problems = []


class Provider(http.server.BaseHTTPRequestHandler):
    said, status, delay = 0, 200, 0

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        Provider.said += 1
        answer = json.dumps({"text": f"Dictation number {Provider.said}, Grüße."}).encode()
        status = Provider.status
        time.sleep(Provider.delay)
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(answer)))
        # Nobody waits any more for the answer to a cancelled one.
        try: self.end_headers(), self.wfile.write(answer)
        except OSError: pass

    def log_message(self, *_): pass


def get(port, path, **query):
    url = f"http://127.0.0.1:{port}/{path}" + ("?" + urllib.parse.urlencode(query) if query else "")
    try:
        with urllib.request.urlopen(url, timeout=15) as response: return json.loads(response.read())
    except urllib.error.HTTPError as error:
        raise RuntimeError(f"{path}: {error.read().decode()}") from None


def until(what, seconds, check):
    """The seconds it took, or None."""
    start = time.monotonic()
    while time.monotonic() - start < seconds:
        try:
            if check(): return time.monotonic() - start
        except OSError: pass
        time.sleep(0.04)
    return None


class Satz:
    """The Mac's satz answers to notifications and writes a file, the others speak HTTP."""

    def __init__(self, server):
        clip = str(ROOT / "Resources" / "speedtest.wav")
        clips = (";" if WINDOWS else ":").join([clip] * 40)
        address = f"http://127.0.0.1:{server}/v1"
        if MAC:
            self.state_file = work / "state.json"
            self.sender = work / "satzdev"
            subprocess.run(["swiftc", "-O", str(ROOT / "scripts/e2e/satzdev.swift"), "-o", str(self.sender)], check=True)
            # A home of its own: no key of the user's is read, none is written.
            keys = work / "home/Library/Application Support/satz/keys"
            keys.mkdir(parents=True, exist_ok=True)
            (keys / "custom").write_text("synthetic")
            arguments = ["--dev-control", str(self.state_file), "--test-audio", clips, "--test-paste",
                         "-provider", "custom", "-customBaseURL", address, "-models", "{custom = m;}", "-language", "en", "-cleansText", "NO", "-keepsOnClipboard", "NO"]
        else:
            data = work / "data"
            (data / "keys").mkdir(parents=True, exist_ok=True)
            (data / "keys" / "custom").write_text("synthetic")
            (data / "preferences.json").write_text(json.dumps({"provider": "custom", "customBaseURL": address, "models": {"custom": "m"}, "language": "en", "historyLimit": 10}))
            arguments = [f"--user-data-dir={data}", "--no-sandbox", "--dev-control", str(SATZ_PORT), "--test-update", "current", "--test-audio", clips, "--test-paste"]
        if options.cancel: arguments.remove("--test-paste")
        environment = os.environ | {"CFFIXED_USER_HOME": str(work / "home")}
        if options.no_helper: environment["PATH"] = os.pathsep.join(p for p in environment["PATH"].split(os.pathsep) if "powershell" not in p.lower())
        self.app = subprocess.Popen([*options.satz, *arguments], stdout=log, stderr=log, env=environment)
        if until("satz", 60, lambda: self.phase() == "idle") is None: stop("satz did not start")

    def say(self, command):
        if MAC: subprocess.run([str(self.sender), f"@{self.state_file}|{command}"], check=True)
        else: get(SATZ_PORT, command)

    def phase(self):
        if not MAC: return get(SATZ_PORT, "state")["phase"]["kind"]
        self.state_file.unlink(missing_ok=True)
        self.say("dump")
        for _ in range(50):
            try: return json.loads(self.state_file.read_text())["phase"].split("(")[0]
            except (OSError, ValueError): time.sleep(0.01)
        return None


    def quit(self):
        self.app.terminate()
        try: self.app.wait(5)
        except subprocess.TimeoutExpired: self.app.kill()


def stop(why=None):
    if why:
        log.flush()
        print("FAILED:", why)
        print("\n".join((work / "satz.log").read_text(errors="replace").splitlines()[-60:]))
    try: get(TARGET_PORT, "quit")
    except OSError: pass
    if satz: satz.quit()
    sys.exit(1 if why or problems else 0)


def check(kind, visible, times=2, change=None):
    """`visible`: whether the app shows its fields to others (Accessibility)."""
    name = f"{kind}, {'shows its fields' if visible else 'shows no fields'}" + (f", {change} meanwhile" if change else "")
    problem = lambda text: (problems.append(f"{name}: {text}"), print(f"  PROBLEM: {text}"))
    print(name)
    get(TARGET_PORT, "show", kind=kind, ax=int(visible))
    if until("focus", 8, lambda: get(TARGET_PORT, "state")["focused"]) is None: return problem("the test window did not get the keyboard")
    time.sleep(0.4)
    before = get(TARGET_PORT, "clipboard")["print"]
    expected = []
    for _ in range(times):
        said = Provider.said
        satz.say("press")
        if until("listening", 5, lambda: satz.phase() == "listening") is None: return problem(f"satz does not listen but is {satz.phase()}")
        time.sleep(1.2)
        if change: get(TARGET_PORT, "ax", on=int(change == "fields shown"))
        satz.say("press")
        start = time.monotonic()
        until("sent", 5, lambda: Provider.said > said)
        expected.append(f"Dictation number {Provider.said}, Grüße.")
        # On Windows satz looks up where the text goes with a helper that takes
        # seconds to start. A dictation right after satz itself waits for it,
        # and the next one waits for that.
        starting = 15 if WINDOWS and Provider.said <= 2 else 0
        arrived = until("arrived", ARRIVES + starting, lambda: get(TARGET_PORT, "state")["text"].count(expected[-1]) == 1)
        if arrived is None: problem(f"{len(expected)}. dictation did not arrive, the field holds {get(TARGET_PORT, 'state')['text']!r}")
        until("over", 5 + starting, lambda: satz.phase() != "finishing")
        ready, phase = time.monotonic() - start, satz.phase()
        print(f"  {len(expected)}. arrived {'never' if arrived is None else 'yes'}, ready after {ready:.1f} s, card: {phase}")
        if phase != "idle": problem(f"the card says {phase}")
        if ready > READY + starting + (1.5 if kind == "slow" else 0): problem(f"ready only after {ready:.1f} s")
    if until("clipboard", 6, lambda: get(TARGET_PORT, "clipboard")["print"] == before) is None: problem("the clipboard is not what it was")
    text = get(TARGET_PORT, "state")["text"]
    for one in expected:
        if text.count(one) != 1: problem(f"{one!r} is there {text.count(one)} times")


def check_cancel(server):
    """What satz leaves on the disk, as the files it finds at its next start."""
    global satz
    folder = (work if MAC else work / "data") / "recordings"
    def problem(text): problems.append(text); print(f"  PROBLEM: {text}")
    def kept(): return sorted(json.loads((one / "dictation.json").read_text(encoding="utf8")).get("failure") or "running" for one in folder.iterdir() if (one / "dictation.json").exists()) if folder.exists() else []
    def expect(what, phase, files, seconds=5):
        if until("phase", seconds, lambda: satz.phase() == phase) is None: problem(f"{what}: the card says {satz.phase()}, not {phase}")
        if until("files", seconds, lambda: kept() == sorted(files)) is None: problem(f"{what}: on the disk is {kept()}, not {sorted(files)}")
        # Not back a moment later either: satz writes every five seconds.
        time.sleep(5.5)
        if kept() != sorted(files): problem(f"{what}, 5 s later: on the disk is {kept()}, not {sorted(files)}")
        print(f"  {what}: {kept() or 'nothing on the disk'}")
    def talk():
        satz.say("press")
        if until("listening", 5, lambda: satz.phase() == "listening") is None: return problem(f"satz does not listen but is {satz.phase()}")
        if until("written", 8, lambda: "running" in kept()) is None: problem("nothing was written down while talking")

    # What 0.5.1 left there: one cancelled, one nothing was heard in, one refused.
    for failure, closed in (("Discarded", True), ("Nothing heard", True), ("Not understood", None)):
        one = folder / (str(uuid.uuid4()).upper() if MAC else str(uuid.uuid4()))
        one.mkdir(parents=True)
        shutil.copy(ROOT / "Resources" / "speedtest.wav", one / "1-0.wav")
        draft = {"started": 820000000 if MAC else "2026-12-28T12:00:00.000Z", "runs": [], "segments": [{"id": 1, "file": "1-0.wav", "transcribed": 0}], "activeID": None, "nextID": 2, "failure": failure}
        (one / "dictation.json").write_text(json.dumps({k: v for k, v in (draft | {"closed": closed}).items() if v is not None or k == "activeID"}))
    satz = Satz(server)
    rest = ["Nothing heard", "Not understood"]
    expect("after the update", "idle", rest, 15)

    talk(); satz.say("discard")
    expect("cancelled while talking", "idle", rest, 8)

    talk(); satz.say("discard"); satz.say("undo")
    if until("back", 5, lambda: satz.phase() == "paused" and kept() == sorted([*rest, "running"])) is None and until("written", 6, lambda: kept() == sorted([*rest, "running"])) is None: problem(f"Undo did not bring it back: {satz.phase()}, {kept()}")
    satz.say("press")
    expect("brought back with Undo and finished", "idle", rest)

    Provider.delay = 3
    said = Provider.said
    talk(); satz.say("press")
    if until("sent", 5, lambda: Provider.said > said) is None: problem("nothing was sent")
    satz.say("discard")
    expect("cancelled while writing", "idle", rest, 8)

    Provider.delay, Provider.status = 0, 401
    talk(); satz.say("press")
    if until("refused", 5, lambda: satz.phase() == "failed") is None: problem(f"refused, but the card says {satz.phase()}")
    satz.say("discard")
    if until("saved", 2, lambda: satz.phase() == "saved") is None: problem(f"the card of a refused one says {satz.phase()} after ×")
    if until("closed", 8, lambda: satz.phase() == "idle") is None: problem("the notice stays")
    refused = [one for one in kept() if one not in rest]
    if len(refused) != 1 or refused == ["running"]: problem(f"a refused one was not kept: {kept()}")
    satz.quit()
    satz = Satz(server)
    expect("refused, closed and satz started again", "idle", [*rest, *refused])


satz = None
if options.cancel:
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    check_cancel(server.server_port)
    print("\nALL GOOD" if not problems else "\n" + "\n".join(["PROBLEMS:", *problems]))
    stop("see above" if problems else None)
# The first call on a fresh checkout also says that it downloads Electron.
electron = subprocess.run(["node", "-p", "require('electron')"], cwd=ROOT / "desktop", capture_output=True, text=True, check=True).stdout.strip().splitlines()[-1]
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Provider)
threading.Thread(target=server.serve_forever, daemon=True).start()
environment = {k: v for k, v in os.environ.items() if k != "ELECTRON_RUN_AS_NODE"}
subprocess.Popen([electron, str(ROOT / "scripts/e2e/paste-target"), f"--port={TARGET_PORT}", f"--user-data-dir={work / 'target'}", "--no-sandbox"], env=environment, stdout=log, stderr=log)
if until("target", 30, lambda: get(TARGET_PORT, "clipboard")) is None: stop("the test window did not start")
# On a machine of its own the clipboard gets something to give back. On a
# Mac somebody works at, what is there is left alone and only compared.
if not MAC: get(TARGET_PORT, "copy", text="the user's own copy")
satz = Satz(server.server_port)

cases = [(kind, visible, None) for kind in ("editable", "rich", "textarea", "helper", "slow") for visible in ([False] if platform.system() == "Linux" else [False, True])]
if platform.system() != "Linux": cases += [("editable", True, "fields hidden"), ("editable", False, "fields shown")]
for kind, visible, change in cases:
    if options.only and kind not in options.only.split(","): continue
    check(kind, visible, change=change)
log.flush()
print("\n".join(line for line in (work / "satz.log").read_text(errors="replace").splitlines() if "dev: " not in line and "microphone startup" not in line and "card shown" not in line)[-9000:])
print("\nALL GOOD" if not problems else "\n" + "\n".join(["PROBLEMS:", *problems]))
stop()
