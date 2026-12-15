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

Usage: run.py --old old.dmg|url --new new.dmg --case <case> --keys test|real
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
    # Changing trust asks on screen unless the runner allows it first.
    run("sudo", "security", "authorizationdb", "write", "com.apple.trust-settings.admin", "allow")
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
        return [e for e in map(json.loads, open(self.log)) if e["what"] == what]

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


def press(pattern, seconds=30):
    def attempt():
        r = ax("press", BUNDLE, pattern)
        return r.stdout.strip() if r.returncode == 0 else None
    said = wait(f"a button matching “{pattern}”", attempt, seconds)
    say(said)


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


def install_and_set_up(app, automatic):
    version = info(app)["CFBundleShortVersionString"]
    say(f"Installing PsyNeuView {version}")
    run("ditto", app, APP)
    # Already answered, so no question stands in front of the update.
    default("autoInstallAsked", "true", "-bool")
    default("SUAutomaticallyUpdate", "true" if automatic else "false", "-bool")
    report = os.path.join(WORK, "boot.json")
    options = ["--env", "PSYNEUVIEW_NONINTERACTIVE=1", "--env", f"PSYNEUVIEW_BOOT_REPORT={report}"]
    if os.environ.get("PSYNEUVIEW_PNL_REF"):
        options += ["--env", f"PSYNEUVIEW_PNL_REF={os.environ['PSYNEUVIEW_PNL_REF']}"]
    open_app(*options)
    wait("the first launch to finish", lambda: os.path.exists(report) and os.path.getsize(report) > 0, 1200, 3)
    if not json.load(open(report)).get("healthy"):
        raise Failed("the first launch didn't come up healthy")
    say(f"PsyNeuView {version} is set up and running")
    api("/api/settings/autosave", AUTOSAVE)
    quit_app()
    os.makedirs(os.path.dirname(MODEL), exist_ok=True)
    with open(MODEL, "w") as f:
        f.write(MODEL_TEXT)
    default("reportSendTo", REPORT_TO)
    say("Saved a model and changed settings")


def require_intact():
    if open(MODEL).read() != MODEL_TEXT:
        raise Failed("the saved model changed")
    if default("reportSendTo") != REPORT_TO:
        raise Failed("an app setting was lost")
    kept = api("/api/settings/autosave")
    if {k: kept.get(k) for k in AUTOSAVE} != AUTOSAVE:
        raise Failed(f"a PsyNeuView setting was lost: {kept}")
    say("The saved model and the settings are exactly as they were")


def require_running(version, old_pid):
    """The new version opened by itself, and works."""
    wait(f"PsyNeuView {version} to open by itself",
         lambda: pid() not in (None, old_pid) and running_version() == version, 300)
    say(f"PsyNeuView {version} opened")
    wait("its page", page_is_up, 1200, 3)
    wait("its server", lambda: healthy(), 120, 2)
    if default("lastRunAppVersion") != version:
        raise Failed(f"the app that ran says it is {default('lastRunAppVersion')}")
    run("codesign", "--verify", "--strict", APP)
    shot("upgraded")


def healthy():
    try:
        return bool(api("/api/settings/info"))
    except (OSError, ValueError):
        return False


# ── The cases ───────────────────────────────────────────────────────────────

SLOW = 500_000  # bytes a second: about two and a half minutes for the DMG


def relaunch_with(feed, offer, rate):
    """Open the app as a person does, with a newer version already out: the
    launch check finds it 5 s in, as on 2026-12-15."""
    feed.set(items=[offer], rate=rate)
    open_app()
    wait("the page", page_is_up, 300, 1)
    wait("the download to begin", lambda: feed.requests("download"), 60)
    say(f"Downloading {offer['version']}; the app says: {update_words()}")


def one_click(feed, old, new):
    """Install and restart, once, while the update downloads."""
    relaunch_with(feed, new, SLOW)
    before = pid()
    if remembers_clicks():
        wait("the download's progress", lambda: re.search(r"Downloading \S+… \d+%", screen()), 60)
        shot("1-downloading")
        press("^Restart when ready$")
        wait("the click to be shown", lambda: f"PsyNeuView will restart when {new['version']} has downloaded" in screen(), 10)
        shot("2-click-remembered")
        say(f"One click, remembered: {update_words()}")
        if feed.requests("sent"):
            raise Failed("the download had already finished, so this didn't test a click during it")
        feed.set(rate=0)
        wait("the download to finish", lambda: feed.requests("sent"), 120)
        # Nothing else is pressed.
    else:
        press("^Install and restart$")
        time.sleep(5)
        ignored = pid() == before and not feed.requests("sent")
        say(f"{old} has the reported bug: the click during the download {'did nothing' if ignored else 'worked'}")
        feed.set(rate=0)
        wait("the update to be ready", lambda: re.search(r"button: Restart to update to", screen()), 300)
        shot("2-ready")
        press("^Restart to update to ")
    require_running(new["version"], before)


def remembers_clicks():
    """Whether this app has #130: its Info.plist can't say, its words can."""
    binary = os.path.join(APP, "Contents/MacOS/PsyNeuView")
    with open(binary, "rb") as f:
        return b"pnv:app-update-progress" in f.read()


CASES = {"one-click": one_click}


# ── The run ─────────────────────────────────────────────────────────────────

def main():
    p = argparse.ArgumentParser()
    p.add_argument("--old", required=True, help="the installed version: a DMG, its address, or an .app")
    p.add_argument("--new", required=True, help="the version it is offered")
    p.add_argument("--case", choices=CASES, default="one-click")
    p.add_argument("--keys", choices=["test", "real"], default="test")
    p.add_argument("--signature", help="the new DMG's real signature (--keys real)")
    p.add_argument("--old-version", help="call the installed copy this version (--keys test)")
    p.add_argument("--new-version", help="call the offered copy this version (--keys test)")
    a = p.parse_args()
    refuse_a_persons_mac()
    os.makedirs(OUT)
    for tool in ("ax", "edkey"):
        run("swiftc", "-O", os.path.join(HERE, f"{tool}.swift"), "-o", os.path.join(WORK, tool))
    if ax("trusted").stdout.strip() != "1":
        raise Failed("macOS won't let this runner press buttons (no accessibility permission)")

    old = app_from(a.old, "old")
    new = app_from(a.new, "new")
    files = os.path.join(WORK, "files")
    os.makedirs(files)
    if a.keys == "test":
        private, public = run(os.path.join(WORK, "edkey"), "new").split()
        rekey(old, public, a.old_version)
        rekey(new, public, a.new_version)
        dmg = package(new, files)
        signature = run(os.path.join(WORK, "edkey"), "sign", dmg, stdin=private)
    else:
        if not a.signature or not a.new.endswith(".dmg"):
            sys.exit("--keys real needs the new version's DMG and its --signature")
        dmg = shutil.copy(a.new, files)
        signature = a.signature
    offer = item(new, dmg, signature)
    old_version = info(old)["CFBundleShortVersionString"]
    say(f"{old_version} → {offer['version']}, {a.case}, {a.keys} key")

    feed = Feed(*trust_the_test_feed())
    try:
        install_and_set_up(old, automatic=True)
        CASES[a.case](feed, old_version, offer)
        require_intact()
        say(f"PASSED: {old_version} → {offer['version']}, {a.case}")
    except (Failed, OSError, subprocess.SubprocessError) as e:
        say(f"FAILED: {e}")
        say("On screen:\n" + screen())
        shot("failed")
        sys.exit(1)
    finally:
        logs = f"{HOME}/Library/Logs/PsyNeuView"
        if os.path.isdir(logs):
            shutil.copytree(logs, os.path.join(OUT, "app-logs"), dirs_exist_ok=True)
        feed.stop()


if __name__ == "__main__":
    main()
