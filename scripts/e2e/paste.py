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

The transcription comes from a stand-in on this machine: no key, no cost.
"""
import argparse, http.server, json, os, pathlib, platform, shutil, subprocess, sys, tempfile, threading, time, urllib.error, urllib.parse, urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[2]
MAC, WINDOWS = platform.system() == "Darwin", platform.system() == "Windows"
SATZ_PORT, TARGET_PORT = 48791, 48792
# From the second press to the words in the field, and to satz being ready.
ARRIVES, READY = 4, 1.5

options = argparse.ArgumentParser()
options.add_argument("satz", nargs="+")
options.add_argument("--only", default="")
options.add_argument("--no-helper", action="store_true")
options = options.parse_args()

work = pathlib.Path(tempfile.mkdtemp(prefix="satz-paste-")).resolve()
log = open(work / "satz.log", "w")
problems = []


class Provider(http.server.BaseHTTPRequestHandler):
    said = 0

    def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        Provider.said += 1
        answer = json.dumps({"text": f"Dictation number {Provider.said}, Grüße."}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(answer)))
        self.end_headers()
        self.wfile.write(answer)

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
            keys.mkdir(parents=True)
            (keys / "custom").write_text("synthetic")
            arguments = ["--dev-control", str(self.state_file), "--test-audio", clips, "--test-paste",
                         "-provider", "custom", "-customBaseURL", address, "-models", "{custom = m;}", "-language", "en", "-cleansText", "NO", "-keepsOnClipboard", "NO"]
        else:
            data = work / "data"
            (data / "keys").mkdir(parents=True)
            (data / "keys" / "custom").write_text("synthetic")
            (data / "preferences.json").write_text(json.dumps({"provider": "custom", "customBaseURL": address, "models": {"custom": "m"}, "language": "en", "historyLimit": 10}))
            arguments = [f"--user-data-dir={data}", "--no-sandbox", "--dev-control", str(SATZ_PORT), "--test-update", "current", "--test-audio", clips, "--test-paste"]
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


def stop(why=None):
    if why:
        log.flush()
        print("FAILED:", why)
        print("\n".join((work / "satz.log").read_text(errors="replace").splitlines()[-60:]))
    try: get(TARGET_PORT, "quit")
    except OSError: pass
    if satz:
        satz.app.terminate()
        try: satz.app.wait(5)
        except subprocess.TimeoutExpired: satz.app.kill()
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


satz = None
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
