# SPDX-License-Identifier: GPL-2.0-or-later
#
# Tries the installed app in real use: the real screen, lock and messages.
# Only for a test machine, because it replaces the settings.

import base64
import os
import plistlib
import shutil
import socket
import struct
import subprocess
import tempfile
import time
import zlib

import test_app
import veyon_messages as vm

AGENT = "gui/%d/local.veyon-mac.agent" % os.getuid()
SETTINGS = "/Library/Application Support/VeyonMac/settings.plist"


def photo(name, path=None):
    """Put a small picture into the log."""
    if path is None:
        path = "build/%s.png" % name
        subprocess.run(["screencapture", "-x", path], check=True)
    small = "build/%s.jpg" % name
    subprocess.run(["sips", "-Z", "1100", "-s", "format", "jpeg", "-s", "formatOptions", "50",
                    path, "--out", small], check=True, stdout=subprocess.DEVNULL)
    with open(small, "rb") as file:
        print("PHOTO %s %s" % (name, base64.b64encode(file.read()).decode()))


def save_png(path, picture):
    rows = b"".join(b"\0" + b"".join(struct.pack(">I", p or 0)[1:] for p in row) for row in picture)
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    with open(path, "wb") as file:
        file.write(b"\x89PNG\r\n\x1a\n"
                   + chunk(b"IHDR", struct.pack(">IIBBBBB", len(picture[0]), len(picture), 8, 2, 0, 0, 0))
                   + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def process_id():
    text = subprocess.run(["launchctl", "print", AGENT], stdout=subprocess.PIPE).stdout.decode()
    return [line.strip() for line in text.splitlines() if line.strip().startswith("pid =")]


def connect_and_capture(name):
    master = test_app.Master().login("build/key.pem")
    assert vm.recv_exact(master.sock, 4) == b"\0\0\0\0"
    master.sock.sendall(b"\1")
    head = vm.recv_exact(master.sock, 24)
    width, height = struct.unpack(">HH", head[:4])
    vm.recv_exact(master.sock, 3)
    test_app.WIDTH, test_app.HEIGHT = width, height
    master.picture = [[None] * width for _ in range(height)]
    master.encodings(16, 0, -223)
    start = time.time()
    master.request(0)
    parts = master.next_update()
    print("%s: %d x %d, %d parts, %.1f s" % (name, width, height, parts, time.time() - start))
    assert all(p is not None for row in master.picture for p in row)
    save_png("build/%s.png" % name, master.picture)
    photo(name, "build/%s.png" % name)
    return master


def allow(service):
    # Stands in for the click in System Settings. This works only on test
    # machines, whose system protection is turned off.
    subprocess.run(["sudo", "sqlite3", "/Library/Application Support/com.apple.TCC/TCC.db",
                    "INSERT OR REPLACE INTO access (service, client, client_type, auth_value, "
                    "auth_reason, auth_version, indirect_object_identifier, flags) VALUES "
                    "('%s', 'local.veyon-mac', 0, 2, 4, 1, 'UNUSED', 0)" % service], check=True)


def restart():
    subprocess.run(["launchctl", "kickstart", "-k", AGENT], check=True)
    time.sleep(5)


def script(text):
    # only for more photos, so a refusal does not matter
    try:
        subprocess.run(["osascript", "-e", text], stdout=subprocess.DEVNULL, stderr=subprocess.STDOUT,
                       timeout=20, check=True)
    except subprocess.SubprocessError as error:
        print("script:", type(error).__name__)
    time.sleep(2)


def clear_photo(name):
    """A picture without the questions of macOS that newer systems show on top."""
    subprocess.run(["sudo", "killall", "UserNotificationCenter"], stderr=subprocess.DEVNULL)
    time.sleep(2)
    photo(name)
    # only the window, for docs/images
    place = subprocess.run(["osascript", "-e", 'tell application "System Events" to tell window 1 of process '
                            '"VeyonMac" to get position & size'], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=20).stdout.decode()
    if place.count(",") == 3:
        subprocess.run(["screencapture", "-x", "-R" + place.strip().replace(" ", ""),
                        "build/crop-%s.png" % name])


def click_through_setup():
    """What a person does: choose the key folder, then the password question must appear."""
    folder = "/Users/Shared/teacher"
    os.makedirs(folder, exist_ok=True)
    test_app.openssl("genrsa", "-out", "build/first.pem", "2048")
    test_app.openssl("rsa", "-in", "build/first.pem", "-pubout", "-out", folder + "/key")
    app = 'tell application "System Events" to tell process "VeyonMac" to '
    keys = 'tell application "System Events" to '
    script(app + "set frontmost to true")  # as a real click does
    script(app + 'click button "Choose key…" of window 1')
    script(keys + 'keystroke "g" using {command down, shift down}')
    script(keys + 'keystroke "%s"' % folder)
    script(keys + "key code 36")
    photo("setup-choose")
    script(keys + "key code 36")
    time.sleep(3)
    clear = subprocess.run(["pgrep", "-lf", "with administrator privileges"], stdout=subprocess.PIPE)
    print("password question:", clear.stdout.decode().strip()[:60] or "MISSING")
    photo("setup-password")
    assert clear.stdout, "no password question"
    subprocess.run(["pkill", "-f", "with administrator privileges"])
    time.sleep(2)
    photo("setup-cancelled")
    restart()
    script(app + 'click button "Allow…" of window 1')  # the first one: Screen Recording
    time.sleep(4)
    photo("setup-allow")
    subprocess.run(["killall", "System Settings"], stderr=subprocess.DEVNULL)


def main():
    clear_photo("window")
    click_through_setup()
    test_app.PORT = 11100
    test_app.openssl("genrsa", "-out", "build/key.pem", "4096")
    public = test_app.openssl("rsa", "-in", "build/key.pem", "-pubout").decode()
    with open("build/settings.plist", "wb") as file:
        plistlib.dump({"keyName": "teacher", "publicKey": public, "masters": []}, file)
    subprocess.run(["sudo", "mkdir", "-p", os.path.dirname(SETTINGS)], check=True)
    subprocess.run(["sudo", "install", "-o", "root", "-g", "wheel", "-m", "644",
                    "build/settings.plist", SETTINGS], check=True)
    restart()
    connect_and_capture("no-permission").sock.close()

    allow("kTCCServiceScreenCapture")
    allow("kTCCServiceAccessibility")
    restart()
    before = process_id()
    master = connect_and_capture("captured")
    photo("connected")

    master.send(vm.TEXT_MESSAGE, 0, {"0": "<p>Please open <b>page 5</b>.</p>", "1": 1, "2": "Hello"})
    time.sleep(2)
    photo("message")

    master.send(vm.SCREEN_LOCK, 0)
    assert master.wait_for(vm.ACTIVE_FEATURES)["0"] in ([], ["{%s}" % vm.SCREEN_LOCK])
    time.sleep(3)
    photo("locked")
    master.send(vm.SCREEN_LOCK, 1)
    time.sleep(3)
    photo("unlocked")
    time.sleep(8)
    photo("unlocked-later")

    # real mouse: click OK in the message
    for buttons in (0, 1, 0):
        master.sock.sendall(struct.pack(">BBHH", 5, buttons, 510, 316))
        time.sleep(0.2)
    time.sleep(2)
    photo("clicked")

    # real keyboard: Ctrl (= Command) + Space opens Spotlight, then type
    def key(symbol, down):
        master.sock.sendall(struct.pack(">BBxxI", 4, down, symbol))
        time.sleep(0.05)
    key(0xFFE3, 1), key(0x20, 1), key(0x20, 0), key(0xFFE3, 0)
    time.sleep(2)
    for letter in "Hello Mac 5@x":
        key(ord(letter), 1), key(ord(letter), 0)
    time.sleep(2)
    photo("typed")

    key(0xFF1B, 1), key(0xFF1B, 0), key(0xFF1B, 1), key(0xFF1B, 0)  # close Spotlight

    # "Lock input devices": the master can still use the mouse
    master.send(vm.TEXT_MESSAGE, 0, {"0": "Second message", "1": 1, "2": ""})
    time.sleep(1)
    master.send(vm.INPUT_LOCK, 0)
    time.sleep(2)
    photo("input-locked")
    for buttons in (0, 1, 0):
        master.sock.sendall(struct.pack(">BBHH", 5, buttons, 510, 316))
        time.sleep(0.2)
    time.sleep(2)
    photo("input-locked-clicked")
    master.send(vm.INPUT_LOCK, 1)

    # opening the app again shows its window
    subprocess.run(["open", "/Applications/VeyonMac.app"], check=True)
    time.sleep(3)
    clear_photo("window-connected")
    script('tell application "System Events" to tell process "VeyonMac" to '
           'click button "Advanced settings" of window 1')
    clear_photo("window-advanced")
    script('tell application "System Events" to tell appearance preferences to set dark mode to true')
    clear_photo("window-dark")
    script('tell application "System Events" to tell appearance preferences to set dark mode to false')

    master.send(vm.MONITORING)
    master.wait_for(vm.MONITORING)
    assert process_id() == before, "the app has crashed and was restarted"
    print("the app kept running:", before)

    check_power(master)
    check_update()
    check_uninstall()


def check_power(master):
    """Restart and shutdown up to the last moment: another program stands in for /sbin/shutdown."""
    result = tempfile.mkdtemp() + "/result"
    with open("/tmp/fake-shutdown", "w") as file:
        file.write("#!/bin/sh\necho \"$(id -u) $*\" >> \"%s\"\n" % result)
    os.chmod("/tmp/fake-shutdown", 0o755)
    subprocess.run(["sudo", "launchctl", "bootout", "system/local.veyon-mac.helper"], check=True)
    helper = subprocess.Popen(["sudo", "build/VeyonMacTest", "--helper"])
    time.sleep(2)
    master.send(vm.REBOOT)
    time.sleep(1)
    master.send(vm.POWER_DOWN)
    time.sleep(1)
    master.send(vm.POWER_DOWN_DELAYED, 0, {"0": 3})
    time.sleep(2)
    photo("power-delayed")
    time.sleep(4)
    with open(result) as file:
        lines = file.read().splitlines()
    print("power:", lines)
    assert lines == ["0 -r now", "0 -h now", "0 -h now"], lines
    subprocess.run(["sudo", "pkill", "-f", "VeyonMacTest"])
    helper.wait()
    master.sock.close()


def permissions():
    text = subprocess.run(["sudo", "sqlite3", "/Library/Application Support/com.apple.TCC/TCC.db",
                           "SELECT service, auth_value FROM access WHERE client = 'local.veyon-mac' "
                           "ORDER BY service"], stdout=subprocess.PIPE, check=True).stdout.decode()
    print("permissions:", text.split())
    # value 2 means allowed; macOS adds a line with 0 as soon as the app asks
    return [line.split("|")[0] for line in text.split() if line.endswith("|2")]


def install(package):
    subprocess.run(["sudo", "installer", "-pkg", package, "-target", "/"], check=True,
                   stdout=subprocess.DEVNULL)
    time.sleep(6)


def check_update():
    both = ["kTCCServiceAccessibility", "kTCCServiceScreenCapture"]
    assert permissions() == both, permissions()
    install("build/Install VeyonMac.pkg")
    assert permissions() == both, "installing the same version again must keep the permissions"
    connect_and_capture("reinstalled").sock.close()

    folder = tempfile.mkdtemp()
    for name in ("build.sh", "LICENSE"):
        shutil.copy(name, folder)
    for name in ("src", "packaging"):
        shutil.copytree(name, folder + "/" + name)
    subprocess.run(["bash", folder + "/build.sh"], check=True, env=dict(os.environ, VERSION="9.9"),
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    install(folder + "/build/Install VeyonMac.pkg")
    assert permissions() == [], "a new version must ask again: %r" % permissions()
    connect_and_capture("updated").sock.close()  # the settings are still there
    photo("window-updated")


def check_uninstall():
    subprocess.run(["sudo", "bash", "/Applications/VeyonMac.app/Contents/Resources/uninstall.sh",
                    str(os.getuid())], check=True)
    time.sleep(4)
    for path in ("/Applications/VeyonMac.app", os.path.dirname(SETTINGS),
                 "/Library/LaunchAgents/local.veyon-mac.agent.plist",
                 "/Library/LaunchDaemons/local.veyon-mac.helper.plist"):
        assert not os.path.exists(path), path
    assert not process_id()
    try:
        socket.create_connection(("127.0.0.1", 11100), timeout=2).close()
    except OSError:
        print("uninstalled completely")
    else:
        raise AssertionError("still answers")


if __name__ == "__main__":
    try:
        main()
    except BaseException:
        photo("failed")
        if process_id():
            subprocess.run(["sudo", "sample", process_id()[0].split()[-1], "1", "-mayDie",
                            "-file", "build/sample.txt"])
            with open("build/sample.txt") as file:
                print("SAMPLE\n" + file.read()[:12000])
        raise
