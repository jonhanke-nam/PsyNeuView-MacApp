#!/usr/bin/env python3
"""Upgrade a real installed app (#130). GitHub Actions only.

Until this existed, every updater test used stand-ins, so an update that did
nothing when clicked, and one that took two restarts, both reached a person.

What it does, on a runner that has never seen PsyNeuView:

  1. installs an earlier PsyNeuView into /Applications from its DMG, and
     starts it, so it sets itself up as a new user's does;
  2. saves a model and changes settings, the way a person's would be;
  3. offers it the new build through a test feed, over a slow connection;
  4. presses the buttons on screen, through macOS accessibility;
  5. requires the new version to open by itself, its page to load, and the
     model and settings to be exactly as they were.

The feed. The app's feed address is fixed in its Info.plist, and nothing in the
app can change it: no setting, no environment variable. So the *runner* is
changed instead: its hosts file sends the feed's host name to this machine,
and its own keychain trusts a certificate made for this run. That takes
administrator rights over the Mac, which is why it weakens nothing that ships.

The signature. Sparkle installs only what is signed with the key the installed
app carries. `--keys real` uses the published apps and the release's real
signature, untouched. `--keys test`, for pull requests, which have no signing
key, swaps the key in the copies' Info.plist for one made for this run and
signs them again ad hoc; the code is the same, the identity is not.

Usage: run.py --old old.dmg|url --new new.dmg --cases <case,…> --keys test|real

Several cases run one after another on one runner, each upgrading what the last
one left to the next version: the same build, under the next number.
"""
import argparse, json, os, plistlib, re, shutil, subprocess, sys, time, urllib.request

BUNDLE = "com.psyneuview.macapp"
APP = "/Applications/PsyNeuView.app"
HOST = "jonhanke-nam.github.io"
HOME = os.path.expanduser("~")
HERE = os.path.dirname(os.path.abspath(__file__))
WORK = os.path.join(os.environ.get("RUNNER_TEMP", "/nonexistent"), "upgrade-test")
OUT = os.path.join(WORK, "evidence")
MODEL = os.path.join(HOME, "Documents/PsyNeuView-My-Models/upgrade_test_model.py")
MODEL_TEXT = ("import psyneulink as pnl\n\n# Saved before the upgrade.\n"
              "a = pnl.TransferMechanism(name='a')\nb = pnl.TransferMechanism(name='b')\n"
              "comp = pnl.Composition(name='upgrade_test', pathways=[[a, b]])\n")
REPORT_TO = "upgrade-test@example.org"
AUTOSAVE = {"enabled": True, "seconds": 17}

started = time.time()


class Failed(Exception):
    pass


def say(text):
    print(f"[{time.time() - started:6.0f}s] {text}", flush=True)


def run(*cmd, check=True, stdin=None, quiet=False):
    r = subprocess.run(cmd, input=stdin, capture_output=True, text=True)
    if check and r.returncode != 0:
        raise Failed(f"{' '.join(cmd[:4])} failed ({r.returncode}): {(r.stderr or r.stdout).strip()[-800:]}")
    return r.stdout.strip()


def wait(what, test, seconds, every=1.0):
    end = time.time() + seconds
    while time.time() < end:
        value = test()
        if value:
            return value
        time.sleep(every)
    raise Failed(f"waited {seconds} s for {what}")


# ── The runner ──────────────────────────────────────────────────────────────

def refuse_a_persons_mac():
    """It installs, quits and replaces PsyNeuView. Never on a person's Mac."""
    if os.environ.get("GITHUB_ACTIONS") != "true" or os.environ.get("RUNNER_ENVIRONMENT") != "github-hosted":
        sys.exit("This test installs and replaces /Applications/PsyNeuView.app. It runs only on a GitHub-hosted runner.")
    for path in (APP, f"{HOME}/Library/Application Support/PsyNeuView", f"{HOME}/.psyneuview", f"{HOME}/.psyneuview.json"):
        if os.path.exists(path):
            sys.exit(f"{path} is already here. This test needs a Mac that has never run PsyNeuView.")


def trust_the_test_feed():
    say(f"{HOST} is this runner for the rest of the job")
    ca, cert, key = (os.path.join(WORK, n) for n in ("ca.pem", "cert.pem", "key.pem"))
    ca_key, csr, ext = (os.path.join(WORK, n) for n in ("ca.key", "csr.pem", "ext.cnf"))
    conf = os.path.join(WORK, "ca.cnf")
    with open(conf, "w") as f:
        f.write("[req]\ndistinguished_name=dn\nx509_extensions=v3\nprompt=no\n[dn]\nCN=PsyNeuView upgrade test\n"
                "[v3]\nbasicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign\nsubjectKeyIdentifier=hash\n")
    with open(ext, "w") as f:
        f.write(f"subjectAltName=DNS:{HOST}\nextendedKeyUsage=serverAuth\nbasicConstraints=CA:FALSE\n")
    run("openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "2",
        "-config", conf, "-keyout", ca_key, "-out", ca)
    run("openssl", "req", "-new", "-newkey", "rsa:2048", "-nodes", "-subj", f"/CN={HOST}", "-keyout", key, "-out", csr)
    run("openssl", "x509", "-req", "-sha256", "-days", "2", "-in", csr, "-CA", ca, "-CAkey", ca_key,
        "-CAcreateserial", "-extfile", ext, "-out", cert)
    run("sudo", "security", "add-trusted-cert", "-d", "-r", "trustRoot", "-k", "/Library/Keychains/System.keychain", ca)
    run("sudo", "sh", "-c", f"printf '127.0.0.1 {HOST}\\n::1 {HOST}\\n' >> /etc/hosts; dscacheutil -flushcache; killall -HUP mDNSResponder")
    return cert, key


class Feed:
    def __init__(self, cert, key):
        self.control = os.path.join(WORK, "control.json")
        self.files = os.path.join(WORK, "files")
        self.log = os.path.join(OUT, "feed-requests.jsonl")
        os.makedirs(self.files, exist_ok=True)
        self.state = {"items": [], "rate": 0}
        self.seen = 0
        self.set()
        open(self.log, "w").close()
        os.chmod(self.log, 0o666)
        self.process = subprocess.Popen(
            ["sudo", "/usr/bin/python3", "-I", os.path.join(HERE, "server.py"), self.control, self.files, cert, key, self.log],
            stderr=open(os.path.join(OUT, "feed-server.log"), "w"))
        wait("the test feed", lambda: "listening" in open(self.log).read(), 20, 0.2)
        # As the app will: by name, over HTTPS, trusting the keychain.
        run("/usr/bin/curl", "-fsS", f"https://{HOST}/PsyNeuView-releases/appcast.xml")

    def set(self, **changes):
        self.state.update(changes)
        tmp = self.control + ".tmp"
        with open(tmp, "w") as f:
            json.dump({k: v for k, v in self.state.items() if v is not None}, f)
        os.replace(tmp, self.control)
        os.chmod(self.control, 0o666)

    def requests(self, what):
        """What was asked for since the last `forget`."""
        return [e for e in map(json.loads, open(self.log).readlines()[self.seen:]) if e["what"] == what]

    def forget(self):
        self.seen = len(open(self.log).readlines())

    def stop(self):
        run("sudo", "kill", str(self.process.pid), check=False)


# ── The builds ──────────────────────────────────────────────────────────────

def info(app):
    with open(os.path.join(app, "Contents/Info.plist"), "rb") as f:
        return plistlib.load(f)


def app_from(source, name):
    """The app inside a DMG (a file or an address), or an .app as it is."""
    dest = os.path.join(WORK, name)
    os.makedirs(dest)
    if source.startswith("https://"):
        dmg = os.path.join(dest, "download.dmg")
        say(f"Downloading {source}")
        urllib.request.urlretrieve(source, dmg)
        source = dmg
    if source.endswith(".app"):
        run("ditto", source, os.path.join(dest, "PsyNeuView.app"))
    else:
        mount = os.path.join(dest, "mount")
        run("hdiutil", "attach", "-nobrowse", "-readonly", "-mountpoint", mount, source)
        run("ditto", os.path.join(mount, "PsyNeuView.app"), os.path.join(dest, "PsyNeuView.app"))
        run("hdiutil", "detach", mount)
    return os.path.join(dest, "PsyNeuView.app")


def rekey(app, public_key, version=None):
    """The same app under this run's key, signed ad hoc, and as `version`."""
    path = os.path.join(app, "Contents/Info.plist")
    plist = info(app)
    plist["SUPublicEDKey"] = public_key
    if version:
        plist["CFBundleShortVersionString"] = version
        plist["CFBundleVersion"] = version.replace("-", "")
    with open(path, "wb") as f:
        plistlib.dump(plist, f)
    sparkle = os.path.join(app, "Contents/Frameworks/Sparkle.framework")
    inside = os.path.join(sparkle, "Versions/B")
    for part in ("XPCServices/Downloader.xpc", "XPCServices/Installer.xpc", "Updater.app", "Autoupdate"):
        if os.path.exists(os.path.join(inside, part)):
            run("codesign", "--force", "--sign", "-", os.path.join(inside, part))
    run("codesign", "--force", "--sign", "-", sparkle)
    run("codesign", "--force", "--sign", "-", "--entitlements", os.path.join(HERE, "../../Resources/entitlements.plist"), app)
    run("codesign", "--verify", "--strict", app)


def package(app, files):
    version = info(app)["CFBundleShortVersionString"]
    dmg = os.path.join(files, f"PsyNeuView-{version}.dmg")
    stage = os.path.join(WORK, f"stage-{version}")
    os.makedirs(stage)
    run("ditto", app, os.path.join(stage, "PsyNeuView.app"))
    run("hdiutil", "create", "-srcfolder", stage, "-volname", "PsyNeuView", "-fs", "HFS+", "-format", "UDZO", dmg)
    shutil.rmtree(stage)
    return dmg


def item(app, dmg, signature):
    i = info(app)
    version = i["CFBundleShortVersionString"]
    return {"version": version, "build": i["CFBundleVersion"], "file": os.path.basename(dmg),
            "length": os.path.getsize(dmg), "signature": signature, "channel": "candidates" if "-rc" in version else None}


# ── The app on screen ───────────────────────────────────────────────────────

def ax(*args):
    return subprocess.run([os.path.join(WORK, "ax"), *args], capture_output=True, text=True)


last_screen = None


def screen():
    """Every text and button now on screen, kept in the evidence when it changes."""
    global last_screen
    text = ax("text", BUNDLE).stdout
    if text != last_screen:
        last_screen = text
        with open(os.path.join(OUT, "screen.log"), "a") as f:
            f.write(f"--- {time.time() - started:.0f}s\n{text}\n")
    return text


def shot(name):
    subprocess.run(["screencapture", "-x", os.path.join(OUT, f"{name}.png")], capture_output=True)


def update_words():
    """What the app says about updates now."""
    keep = re.compile(r"PsyNeuView \d|Downloading|Found \d|has downloaded|Getting the update|Preparing|Updated to|didn't|stopped|cut off|Nothing is arriving|Slow")
    return [l for l in screen().splitlines() if keep.search(l)]


def press(pattern, seconds=30, where="press"):
    def attempt():
        r = ax(where, BUNDLE, pattern)
        return r.stdout.strip() if r.returncode == 0 else None
    said = wait(f"a button matching “{pattern}”", attempt, seconds)
    say(said)


def choose(pattern):
    """A menu bar item."""
    r = ax("menu", BUNDLE, pattern)
    if r.returncode != 0:
        raise Failed(f"no menu item matching “{pattern}”")
    say(r.stdout.strip())


def pid():
    out = run("pgrep", "-f", f"^{APP}/Contents/MacOS/PsyNeuView", check=False).split()
    return int(out[0]) if out else None


def running_version():
    return info(APP)["CFBundleShortVersionString"] if pid() else None


def server_port():
    """The running app's PsyNeuView server: its child that listens."""
    app = pid()
    if not app:
        return None
    for child in run("pgrep", "-P", str(app), check=False).split():
        m = re.search(r"127\.0\.0\.1:(\d+)|\*:(\d+)", run("lsof", "-nP", "-a", "-p", child, "-iTCP", "-sTCP:LISTEN", check=False))
        if m:
            return int(m.group(1) or m.group(2))
    return None


def api(path, body=None):
    port = server_port()
    if not port:
        raise OSError("no server")
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}", data=None if body is None else json.dumps(body).encode(),
        headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(request, timeout=20) as r:
        return json.load(r)


SHOW_GRAPH_NOTICE = "text: The show_graph tab is now a developer setting"


def page_is_up():
    return "button: PsyNeuView ▾" in screen()


def open_app(*options):
    run("open", *options, APP)


def quit_app():
    run("osascript", "-e", f'tell application id "{BUNDLE}" to quit', check=False)
    wait("PsyNeuView to quit", lambda: not pid(), 60)


# ── A person's setup ────────────────────────────────────────────────────────

def default(key, value=None, kind="-string"):
    if value is None:
        return run("defaults", "read", BUNDLE, key, check=False)
    run("defaults", "write", BUNDLE, key, kind, value)


def install_and_set_up(app, candidates):
    version = info(app)["CFBundleShortVersionString"]
    say(f"Installing PsyNeuView {version}")
    run("ditto", app, APP)
    # Already answered, so no question stands in front of the update.
    default("autoInstallAsked", "true", "-bool")
    default("receiveReleaseCandidates", "true" if candidates else "false", "-bool")
    report = os.path.join(WORK, "boot.json")
    options = ["--env", "PSYNEUVIEW_NONINTERACTIVE=1", "--env", f"PSYNEUVIEW_BOOT_REPORT={report}"]
    if os.environ.get("PSYNEUVIEW_PNL_REF"):
        options += ["--env", f"PSYNEUVIEW_PNL_REF={os.environ['PSYNEUVIEW_PNL_REF']}"]
    check_signature(f"of {version}, as installed")
    open_app(*options)
    wait("the first launch to finish", lambda: os.path.exists(report) and os.path.getsize(report) > 0, 1200, 3)
    if not json.load(open(report)).get("healthy"):
        raise Failed("the first launch didn't come up healthy")
    say(f"PsyNeuView {version} is set up and running")
    say_start_time(version)
    check_signature(f"of {version}, after its first launch", required=remembers_clicks())
    # Its one-time offer of a tour covers the page, the update notice included.
    # The offer is modal, so once it is up nothing behind it can be read: seeing
    # either one means the page is up.
    wait("the page", lambda: page_is_up() or "button: No thanks" in screen(), 120)
    try:
        press("^No thanks$", 30)
    except Failed:
        say("No tour was offered")
    api("/api/settings/autosave", AUTOSAVE)
    quit_app()
    os.makedirs(os.path.dirname(MODEL), exist_ok=True)
    with open(MODEL, "w") as f:
        f.write(MODEL_TEXT)
    default("reportSendTo", REPORT_TO)
    say("Saved a model and changed settings")


recording = None


def require_intact():
    if open(MODEL).read() != MODEL_TEXT:
        raise Failed("the saved model changed")
    if default("reportSendTo") != REPORT_TO:
        raise Failed("an app setting was lost")
    kept = api("/api/settings/autosave")
    if {k: kept.get(k) for k in AUTOSAVE} != AUTOSAVE:
        raise Failed(f"a PsyNeuView setting was lost: {kept}")
    if recording and (api("/api/diary")["active"] or {}).get("id") != recording:
        raise Failed("the diary isn't recording the same session any more")
    say("The saved model and the settings are exactly as they were")


def require_running(version, old_pid):
    """The new version opened by itself, and works."""
    wait(f"PsyNeuView {version} to open by itself",
         lambda: pid() not in (None, old_pid) and running_version() == version, 300)
    say(f"PsyNeuView {version} opened")
    # A one-time notice for people upgrading can cover the page; like the tour
    # offer it is modal, so seeing it means the page is up. PsyNeuView#856: the
    # show_graph tab became a developer setting, kept on for existing users.
    wait("its page", lambda: page_is_up() or SHOW_GRAPH_NOTICE in screen(), 1200, 3)
    if SHOW_GRAPH_NOTICE in screen():
        say("It says the show_graph tab is now a developer setting, kept on")
        press("^OK$", 30)
        wait("its page, after the notice", page_is_up, 60)
    wait("its server", lambda: healthy(), 120, 2)
    say_start_time(version)
    if default("lastRunAppVersion") != version:
        raise Failed(f"the app that ran says it is {default('lastRunAppVersion')}")
    check_signature(f"of {version}, updated and running")
    shot(f"upgraded-to-{version}")


signature_problems = []


def check_signature(when, required=True):
    """The installed app still matches its signature: nothing in it is missing,
    added or changed. Noted, so the other checks still run; the job fails at
    the end. Versions up to 0.6.21 broke their own signature at their first
    launch, so for a published version it is only said: updating from one that
    is broken must still leave a whole app."""
    r = subprocess.run(["codesign", "--verify", "--deep", "--strict", "--verbose=1", APP], capture_output=True, text=True)
    if r.returncode == 0:
        say(f"Signature {when}: valid")
        return
    # With --deep, macOS 15 says only that something differs; without, which.
    which = subprocess.run(["codesign", "--verify", "--strict", "--verbose=4", APP], capture_output=True, text=True).stderr
    changed = re.findall(r"file (added|modified|missing): (.*)", r.stderr + which)
    say(f"Signature {when}: BROKEN, {len(changed) or 'some'} files differ")
    with open(os.path.join(OUT, "signature.log"), "a") as f:
        f.write(f"--- {when}\n{r.stderr}\n")
    for kind, path in changed[:3]:
        say(f"  {kind}: {path}")
    if required:
        signature_problems.append(f"{when}: {len(changed)} files differ" if changed else f"{when}: {r.stderr.strip()[-200:]}")


def say_start_time(version):
    """The app's own record of how long this start took, step by step."""
    try:
        with open(f"{HOME}/Library/Logs/PsyNeuView/startup-times.jsonl") as f:
            last = json.loads(f.read().splitlines()[-1])
        say(f"Start of {version} took {last['total']:.1f} s ({last['context']}): "
            + ", ".join(f"{k} {v:.1f}" for k, v in last["steps"].items() if v >= 0.05))
    except (OSError, ValueError, KeyError, IndexError) as e:
        say(f"No start time recorded: {e}")


def healthy():
    try:
        return bool(api("/api/settings/info"))
    except (OSError, ValueError):
        return False


# ── The cases ───────────────────────────────────────────────────────────────
#
# Each takes the feed and `offer()`, which makes the next version to offer, and
# returns the version that must be running at the end.

SLOW = 500_000  # bytes a second: about two and a half minutes for the DMG


def relaunch_with(feed, new, rate, automatic=True, downloads=True):
    """Open the app as a person does, with a newer version already out: the
    launch check finds it 5 s in, as on 2026-12-15."""
    if pid():
        quit_app()
    default("SUAutomaticallyUpdate", "true" if automatic else "false", "-bool")
    feed.forget()
    feed.set(items=[new], rate=rate, cut_after=None, stall_after=None)
    open_app()
    wait("the page", page_is_up, 300, 1)
    if downloads:
        wait("the download to begin", lambda: feed.requests("download"), 60)
    say(f"{new['version']} is out; the app says: {update_words()}")
    return pid()


def says(pattern, seconds=30):
    found = wait(f"the app to say “{pattern}”", lambda: re.search(pattern, screen()), seconds, 0.5)
    say(f"It says: {found.group(0)}")


def click_during_download(new):
    press("^Restart when ready$")
    says(f"PsyNeuView will restart when {re.escape(new['version'])} has downloaded", 10)


def let_it_finish(feed):
    if feed.requests("sent"):
        raise Failed("the download had already finished, so this didn't test a click during it")
    feed.set(rate=0)
    wait("the download to finish", lambda: feed.requests("sent"), 120)


def one_click(feed, offer):
    """Restart when ready, once, while the update downloads by itself."""
    new = offer()
    before = relaunch_with(feed, new, SLOW)
    says(r"Downloading \S+… \d+%", 60)
    shot("one-click-1-downloading")
    click_during_download(new)
    shot("one-click-2-remembered")
    let_it_finish(feed)
    # Nothing else is pressed.
    require_running(new["version"], before)
    return new


def one_click_off(feed, offer):
    """Automatic install off: Install and restart downloads, then restarts."""
    new = offer()
    before = relaunch_with(feed, new, SLOW, automatic=False, downloads=False)
    says(f"PsyNeuView {re.escape(new['version'])} is available", 60)
    if feed.requests("download"):
        raise Failed("it downloaded without being asked, with automatic install off")
    press("^Install and restart$")
    says(f"PsyNeuView will restart when {re.escape(new['version'])} has downloaded", 60)
    let_it_finish(feed)
    require_running(new["version"], before)
    return new


def earlier_version(feed, offer):
    """A version already published, whatever it does with the click."""
    new = offer()
    before = relaunch_with(feed, new, SLOW)
    if remembers_clicks():
        click_during_download(new)
        let_it_finish(feed)
    else:
        press("^Install and restart$")
        time.sleep(5)
        did_nothing = pid() == before and not feed.requests("sent")
        say(f"This version has the reported bug: the click during the download "
            f"{'did nothing' if did_nothing else 'did something'}")
        shot("earlier-1-click-during-download")
        let_it_finish(feed)
        press("^Restart to update to ", 300)
    require_running(new["version"], before)
    return new


def slow_then_stuck(feed, offer):
    """A slow connection that then goes silent: each is said, and Try again works."""
    new = offer()
    before = relaunch_with(feed, new, 150_000)
    click_during_download(new)
    says(r"Slow connection: about \d+ min left", 90)
    shot("slow-1")
    feed.set(stall_after=1)
    says("Nothing is arriving; still trying", 60)
    shot("slow-2-stuck")
    says(r"stopped: nothing arrived", 120)
    shot("slow-3-failed")
    feed.forget()
    feed.set(stall_after=None, rate=SLOW)
    press("^Try again$")
    says(f"PsyNeuView will restart when {re.escape(new['version'])} has downloaded", 60)
    let_it_finish(feed)
    require_running(new["version"], before)
    return new


def interrupted(feed, offer):
    """The connection is cut part way: it says so, and Try again works."""
    new = offer()
    before = relaunch_with(feed, new, SLOW)
    click_during_download(new)
    feed.set(cut_after=1)
    says("was cut off", 60)
    shot("interrupted-1")
    if pid() != before:
        raise Failed("the app restarted although the download was cut off")
    feed.forget()
    feed.set(cut_after=None)
    press("^Try again$")
    says(f"PsyNeuView will restart when {re.escape(new['version'])} has downloaded", 60)
    let_it_finish(feed)
    require_running(new["version"], before)
    return new


def quit_during_download(feed, offer):
    """Quitting part way asks first; the next launch starts over and finishes."""
    new = offer()
    old = running_version()
    relaunch_with(feed, new, SLOW)
    choose("^Quit PsyNeuView$")
    says("If you quit now, the download starts over next time", 20)
    shot("quit-1-asks")
    press("^Keep downloading$")
    says(r"Downloading \S+…", 20)
    if not healthy():
        raise Failed("the server stopped although quitting was called off")
    choose("^Quit PsyNeuView$")
    press("^Quit$", 20)
    wait("PsyNeuView to quit", lambda: not pid(), 60)
    time.sleep(10)
    if pid() or info(APP)["CFBundleShortVersionString"] != old:
        raise Failed("a download cut off by quitting installed something")
    before = relaunch_with(feed, new, SLOW)
    click_during_download(new)
    let_it_finish(feed)
    require_running(new["version"], before)
    return new


def newer_while_waiting(feed, offer):
    """One version has downloaded when a newer one comes out: one restart
    reaches the newer (#120)."""
    first, newer = offer(), offer()
    before = relaunch_with(feed, first, 0)
    says(f"Restart to update to {re.escape(first['version'])}", 300)
    feed.forget()
    feed.set(items=[newer, first], rate=SLOW)
    choose("^Check for App Updates")
    says(rf"Downloading {re.escape(newer['version'])}…", 60)
    shot("newer-1-replacing")
    click_during_download(newer)
    let_it_finish(feed)
    require_running(newer["version"], before)
    return newer


def diary_export(feed, offer):
    """Not an update: start a diary from the Mac's File menu, export it, and
    press Save in the real save panel (#135). The session goes on recording
    through the updates after it."""
    global recording
    if not pid():
        open_app()
    wait("the page", page_is_up, 300, 1)
    before = pid()

    def menu(pattern):
        def attempt():
            r = ax("menu", BUNDLE, pattern)
            return r.stdout.strip() if r.returncode == 0 else None
        say(wait(f"the menu item “{pattern}”", attempt, 30))

    menu("^Start Diary Session…$")
    press("^Start recording$")
    recording = wait("the diary to record", lambda: (api("/api/diary")["active"] or {}).get("id"), 30)
    # The server knows before the page has closed the question, and behind a
    # modal dialog the page takes no menu command. While one is open its
    # toolbar isn't in the accessibility tree.
    wait("the question to close", lambda: "button: Recording" in screen(), 30, 0.2)
    menu("^Diary…$")
    press("^Export to Markdown$")
    press("^Save$", 60, where="panel")

    def exported():
        return [os.path.join(d, n) for d in (f"{HOME}/Documents", f"{HOME}/Desktop", f"{HOME}/Downloads", HOME)
                if os.path.isdir(d) for n in os.listdir(d) if re.fullmatch(r"diary-.*\.md", n)]
    found = wait("the diary's file", exported, 60, 0.2)
    shot("diary-export-saved")
    # The diary is a modal dialog, so accessibility sees the page's message
    # only once it is closed.
    press("^Close$")
    says(r"Saved diary-\S+\.md in ~", 10)
    if len(found) != 1 or not open(found[0]).read().startswith("# "):
        raise Failed(f"the exported diary isn't where it was saved: {found}")
    if pid() != before or not page_is_up():
        raise Failed("the page or the app went away when the file was saved")
    if (api("/api/diary")["active"] or {}).get("id") != recording:
        raise Failed("the diary stopped recording when it was exported")
    return {"version": running_version()}


def older_page(feed, offer):
    """This app with a page from before #130, which shows none of it: the app
    says it in short alerts of its own."""
    new = offer()
    before = relaunch_with(feed, new, SLOW)
    press("^Install and restart$")
    says("PsyNeuView will restart when the update has downloaded", 15)
    shot("older-page-1-says-so")
    press("^OK$")
    let_it_finish(feed)
    says(rf"Restart to update to {re.escape(new['version'])}\?", 120)
    shot("older-page-2-asks")
    if pid() != before:
        raise Failed("the app restarted without asking about unsaved work")
    press("^Restart to update$")
    require_running(new["version"], before)
    return new


def with_page_from(app, other):
    """Swap the PsyNeuView an app carries for the one another app carries."""
    def carried(a):
        resources = os.path.join(a, "Contents/Resources")
        return [os.path.join(resources, n) for n in os.listdir(resources) if re.fullmatch(r"psyneuview-.*\.tar\.gz", n)]
    for path in carried(app):
        os.remove(path)
    for path in carried(other):
        shutil.copy(path, os.path.join(app, "Contents/Resources"))


def remembers_clicks():
    """Whether the installed app has #130."""
    with open(os.path.join(APP, "Contents/MacOS/PsyNeuView"), "rb") as f:
        return b"pnv:app-update-progress" in f.read()


CASES = {
    "one-click": one_click, "one-click-off": one_click_off, "earlier-version": earlier_version,
    "slow-then-stuck": slow_then_stuck, "interrupted": interrupted,
    "older-page": older_page, "diary-export": diary_export, "quit-during-download": quit_during_download, "newer-while-waiting": newer_while_waiting,
}


# ── The run ─────────────────────────────────────────────────────────────────

def next_version(version):
    major, minor, patch = version.split("-")[0].split(".")
    return f"{major}.{minor}.{int(patch) + 1}"


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--old", required=True, help="the installed version: a DMG, its address, or an .app")
    p.add_argument("--new", required=True, help="the build it is offered: a DMG or an .app")
    p.add_argument("--cases", required=True, help=f"from: {', '.join(CASES)}")
    p.add_argument("--keys", choices=["test", "real"], default="test")
    p.add_argument("--signature", help="the new DMG's real signature (--keys real)")
    p.add_argument("--old-version", help="call the installed copy this version (--keys test)")
    p.add_argument("--new-version", help="call the first offered copy this version (--keys test)")
    p.add_argument("--page-from", help="carry the PsyNeuView of this published version instead (--keys test)")
    a = p.parse_args()
    cases = a.cases.split(",")
    if unknown := [c for c in cases if c not in CASES]:
        sys.exit(f"no such case: {', '.join(unknown)}")
    if a.keys == "real" and (cases != ["earlier-version"] or not a.signature or not a.new.endswith(".dmg")):
        sys.exit("--keys real offers one real DMG with its --signature, so it runs only earlier-version")
    refuse_a_persons_mac()
    os.makedirs(OUT)
    for tool in ("ax", "edkey"):
        run("swiftc", "-O", os.path.join(HERE, f"{tool}.swift"), "-o", os.path.join(WORK, tool))
    if ax("trusted").stdout.strip() != "1":
        raise Failed("macOS won't let this runner press buttons (no accessibility permission)")

    old, new = app_from(a.old, "old"), app_from(a.new, "new")
    if a.page_from:
        older = app_from(a.page_from, "page-from")
        for app in (old, new):
            with_page_from(app, older)
    files = os.path.join(WORK, "files")
    os.makedirs(files)
    private = public = None
    if a.keys == "test":
        private, public = run(os.path.join(WORK, "edkey"), "new").split()
        rekey(old, public, a.old_version)
    upcoming, last = a.new_version, info(old)["CFBundleShortVersionString"]

    def offer():
        """The next version to offer, packed and signed."""
        nonlocal upcoming, last
        if a.keys == "real":
            return item(new, shutil.copy(a.new, files), a.signature)
        last = upcoming or next_version(last)
        upcoming = None
        rekey(new, public, last)
        dmg = package(new, files)
        return item(new, dmg, run(os.path.join(WORK, "edkey"), "sign", dmg, stdin=private))

    version = info(old)["CFBundleShortVersionString"]
    say(f"Starting from {version}, {a.keys} key")
    feed, case = None, "setting up"
    try:
        feed = Feed(*trust_the_test_feed())
        install_and_set_up(old, candidates="-rc" in version or "-rc" in info(new)["CFBundleShortVersionString"])
        for case in cases:
            say(f"── {case}: {CASES[case].__doc__.splitlines()[0]}")
            reached = CASES[case](feed, offer)["version"]
            require_intact()
            say(f"PASSED {case}: {version} → {reached}")
            summary(f"- Passed: **{case}**, {version} → {reached}")
            version = reached
        if signature_problems:
            raise Failed("the installed app no longer matches its signature: " + "; ".join(signature_problems))
    except (Failed, OSError, subprocess.SubprocessError) as e:
        say(f"FAILED: {e}")
        say("On screen:\n" + screen())
        shot("failed")
        summary(f"- **Failed**: {case}: {e}")
        sys.exit(1)
    finally:
        logs = f"{HOME}/Library/Logs/PsyNeuView"
        if os.path.isdir(logs):
            shutil.copytree(logs, os.path.join(OUT, "app-logs"), dirs_exist_ok=True)
        if feed:
            feed.stop()


def summary(line):
    if path := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(path, "a") as f:
            f.write(line + "\n")


if __name__ == "__main__":
    main()
