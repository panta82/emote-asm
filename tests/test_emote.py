#!/usr/bin/env python3
"""End-to-end tests. Each one runs the real binary on its own private Xvfb.

Needs Xvfb, xdotool, xclip and GTK 3 for Python. Prints latency at the end.
"""

import concurrent.futures
import csv
import ctypes
import os
import re
import shutil
import signal
import statistics
import struct
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
BINARY = ROOT / "build/emote-asm"
sys.path.insert(0, str(ROOT / "tools"))
WIN_W, WIN_H, SCREEN = 515, 500, (1280, 900)
LEFT, TOP = (SCREEN[0] - WIN_W) // 2, (SCREEN[1] - WIN_H) // 2
SHORTCUT = "ctrl+super+space"

RECEIVER = r"""
import os, sys, gi
gi.require_version("Gtk", "3.0")
from gi.repository import GLib, Gtk
window = Gtk.Window(title="Receiver")
window.set_default_size(300, 60)
entry = Gtk.Entry()
window.add(entry)
clicks = [0]
def pressed(*_):
    clicks[0] += 1
entry.connect("button-press-event", pressed)
def dump():
    with open(sys.argv[1] + ".tmp", "w") as f:
        f.write(f"{clicks[0]}\n{entry.get_text()}")
    os.replace(sys.argv[1] + ".tmp", sys.argv[1])
    return True
window.show_all()
entry.grab_focus()
GLib.timeout_add(20, dump)
Gtk.main()
"""


class Session:
    """One private X server with the picker running on it."""

    def __init__(self, number, args=(), state=None, binary=BINARY, start=True):
        self.dir = Path(tempfile.mkdtemp(prefix="emote-test-"))
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.dir),
            "XDG_RUNTIME_DIR": str(self.dir),
            "DISPLAY": f":{number}",
            "LANG": "C.UTF-8",
        }
        self.children = []
        self.binary = binary
        (self.dir / ".local/share/emote-asm").mkdir(parents=True)
        self.state_file = self.dir / ".local/share/emote-asm/state"
        if state is not None:
            self.state_file.write_text(state)
        size = f"{SCREEN[0]}x{SCREEN[1]}x24"
        self.spawn(["Xvfb", f":{number}", "-screen", "0", size, "-nolisten", "tcp", "-noreset"])
        self.wait(lambda: self.run("xdotool", "getmouselocation", check=False).returncode == 0, "Xvfb")
        self.run("xdotool", "mousemove", "640", "20")
        if start:
            self.start(args)

    def start(self, args=()):
        # Before the picker starts: on a cold disk this can outlast its idle timeout.
        listing = subprocess.run(["nm", str(self.binary)], capture_output=True, text=True, check=True).stdout
        self.symbols = {f[2]: int(f[0], 16) for f in map(str.split, listing.splitlines()) if len(f) == 3}
        self.log = open(self.dir / "log", "wb+")
        self.picker = self.spawn([str(self.binary), *args], stderr=self.log)
        self.wait(lambda: self.window() is not None or self.picker.poll() is not None, "the picker")
        if self.picker.poll() is not None:
            raise AssertionError(f"the picker exited with {self.picker.returncode}: {self.stderr()!r}")
        time.sleep(0.15)

    def __enter__(self):
        return self

    def __exit__(self, kind, _value, _trace):
        output = self.stderr() if hasattr(self, "log") else ""
        for child in reversed(self.children):
            if child.poll() is None:
                child.send_signal(signal.SIGTERM)
                try:
                    child.wait(1)
                except subprocess.TimeoutExpired:  # Xvfb can miss the signal
                    child.kill()
                    child.wait()
        shutil.rmtree(self.dir)
        if kind is None and "X error" in output:
            raise AssertionError(output)

    def spawn(self, command, stderr=subprocess.DEVNULL):
        child = subprocess.Popen(command, env=self.env, stdout=subprocess.DEVNULL, stderr=stderr)
        self.children.append(child)
        return child

    def run(self, *command, check=True):
        return subprocess.run(command, env=self.env, check=check, capture_output=True, text=True, timeout=30)

    def wait(self, condition, what, timeout=30):
        deadline = time.monotonic() + timeout
        while not condition():
            if time.monotonic() > deadline:
                raise AssertionError(f"timed out waiting for {what() if callable(what) else what}")
            time.sleep(0.01)

    def stderr(self):
        self.log.seek(0)
        return self.log.read().decode()

    def window(self):
        found = self.run("xdotool", "search", "--name", "^Emote$", check=False).stdout.split()
        return found[0] if found else None

    def key(self, *keys):
        self.run("xdotool", "key", "--delay", "4", *keys)

    def type(self, text):
        self.run("xdotool", "type", "--delay", "4", text)

    def click(self, x, y, button=1):
        self.run("xdotool", "mousemove", str(LEFT + x), str(TOP + y), "click", str(button))

    def number(self, name, size=4):
        """Read one of the picker's own variables."""
        return int.from_bytes(self.memory(name, size), "little")

    def memory(self, name, size):
        for name_, child in (("Xvfb", self.children[0]), ("the picker", self.picker)):
            if child.poll() is not None:
                raise AssertionError(f"{name_} exited with {child.returncode}: {self.stderr()!r}")
        with open(f"/proc/{self.picker.pid}/mem", "rb") as mem:
            mem.seek(self.symbols[name])
            return mem.read(size)

    def visible(self):
        return self.number("visible", 1) == 1

    def open(self):
        self.key(SHORTCUT)
        self.wait(self.visible, "the picker to open")

    def closed(self):
        self.wait(lambda: not self.visible(), "the picker to close")

    def results(self):
        count = self.number("n_disp")
        return list(struct.unpack(f"<{count}H", self.memory("disp", count * 2)))

    def clipboard(self):
        return self.run("xclip", "-selection", "clipboard", "-o").stdout

    def receiver(self):
        path = self.dir / "received"
        self.spawn([sys.executable, "-c", RECEIVER, str(path)])
        self.wait(path.exists, "the receiving window")
        window = self.run("xdotool", "search", "--onlyvisible", "--name", "^Receiver$").stdout.split()[0]
        self.run("xdotool", "windowfocus", "--sync", window)
        time.sleep(0.1)

        def read():
            clicks, text = path.read_text().split("\n", 1)
            return int(clicks), text

        return read


def equal(actual, expected, what=""):
    if actual != expected:
        raise AssertionError(f"{what}: got {actual!r}, expected {expected!r}")


def test_search_and_paste(display):
    with Session(display) as s:
        received = s.receiver()
        s.open()
        s.type("skull")
        s.key("Return")
        s.closed()
        s.wait(lambda: received()[1] == "💀", lambda: f"the paste, got {received()}")
        equal(s.clipboard(), "💀", "clipboard")
        s.type("ok")
        s.wait(lambda: received()[1] == "💀ok", "typing to go back to the window")
        s.wait(s.state_file.exists, "the state file")
        equal(s.state_file.read_text().splitlines()[:2], ["T0", "1 💀"], "state")


def test_multiple(display):
    with Session(display) as s:
        received = s.receiver()
        s.open()
        s.key("shift+Return", "Right", "shift+Return", "Right", "Return")
        s.wait(lambda: received()[1] == "🙂😄❤️", lambda: f"three emojis, got {received()}")
        s.open()
        s.key("shift+Return", "Escape")
        s.closed()
        equal(s.clipboard(), "❤️", "clipboard after closing with an unfinished selection")
        equal(received()[1], "🙂😄❤️", "nothing pasted on Escape")


def test_mouse(display):
    with Session(display) as s:
        received = s.receiver()
        s.open()
        s.click(12 + 49 + 20, 122 + 44 + 20, 3)
        s.click(12 + 20, 122 + 44 + 20)
        s.wait(lambda: received()[1] == "😄🙂", lambda: f"right then left click, got {received()}")
        s.open()
        s.click(14 + 54 * 8 + 27, 92)
        s.wait(lambda: s.number("scroll") > 5000, "the flags category")
        s.run("xdotool", "click", "4")
        s.wait(lambda: s.number("sel") > 0, "selection")
        s.key("Escape")
        s.closed()
        s.open()
        s.run("xdotool", "mousemove", "100", "30", "click", "1")
        s.closed()
        time.sleep(0.1)
        equal(received()[0], 0, "clicks that leaked to the window underneath")
        s.run("xdotool", "click", "1")
        s.wait(lambda: received()[0] == 1, "normal clicks after closing")


def test_shortcut(display):
    with Session(display) as s:
        for _ in range(3):
            s.open()
            s.key(SHORTCUT)
            s.closed()
        # Holding the shortcut must neither flicker nor type spaces.
        s.run("xdotool", "keydown", "ctrl", "keydown", "super", "keydown", "space")
        s.wait(s.visible, "open")
        for _ in range(60):
            time.sleep(0.02)
            if not s.visible():
                raise AssertionError("flickers while the shortcut is held")
        s.run("xdotool", "keyup", "super", "keyup", "ctrl")
        time.sleep(0.2)
        s.run("xdotool", "keyup", "space")
        equal(s.number("query_len"), 0, "query after holding the shortcut")
        s.run("xdotool", "keydown", "ctrl", "keydown", "super", "keydown", "space")
        s.closed()
        for _ in range(60):
            time.sleep(0.02)
            if s.visible():
                raise AssertionError("reopens while the shortcut is held")
        s.run("xdotool", "keyup", "space", "keyup", "super", "keyup", "ctrl")
        time.sleep(0.1)
        equal(s.number("ungrab_due", 1), 0, "keyboard released")
        s.open()
        # Caps Lock and Num Lock must not disable the shortcut.
        s.key("Escape", "Caps_Lock", "Num_Lock")
        s.open()


def test_arguments(display):
    with Session(display, ["--dark", "ctrl+alt+e", "ctrl+shift+space"]) as s:
        s.key("ctrl+alt+e")
        s.wait(s.visible, "the first shortcut")
        s.key("Escape")
        s.closed()
        s.key("ctrl+shift+space")
        s.wait(s.visible, "the second shortcut")
        second = subprocess.run([str(BINARY), "ctrl+alt+e"], env=s.env, capture_output=True, text=True, timeout=5)
        equal((second.returncode, "already uses" in second.stderr), (1, True), "a taken shortcut")
        for bad in ("e", "ctrl+", "hyper+e", "ctrl+foo", ""):
            result = subprocess.run([str(BINARY), bad], env=s.env, capture_output=True, text=True, timeout=5)
            equal((result.returncode, "usage" in result.stderr), (1, True), f"argument {bad!r}")
        nowhere = subprocess.run([str(BINARY)], env={"DISPLAY": ":4242"}, capture_output=True, text=True, timeout=5)
        equal(nowhere.returncode, 1, "missing display")


def test_state(display):
    with Session(display, state="T3\n2 🚀\n9 👍️\n0 💀\nrubbish\n1 nope\n4 🚀\n") as s:
        emojis = load_reference()
        chars = [e["char"].replace("\ufe0f", "") for e in emojis]
        equal([chars[i] for i in s.results()[:3]], ["🚀", "👍", "💀"], "recent emojis")
        s.open()
        s.key("Right", "Return")
        s.wait(lambda: s.state_file.read_text().startswith("T3\n10 👍"), "the updated state")
        equal(s.clipboard().replace("\ufe0f", ""), "👍🏽", "skin tone")
        s.open()
        s.key("ctrl+5", "Return")
        s.closed()
        equal(s.clipboard().replace("\ufe0f", ""), "👍🏿", "changed skin tone")
        s.wait(lambda: s.state_file.read_text().startswith("T5\n11 👍"), "the saved skin tone")
        equal(len(s.state_file.read_text().splitlines()), 4, "state lines")


def load_reference():
    import build_assets

    return build_assets.load_emojis()


def test_search(display):
    """Compare the SIMD search with a plain one over the same data."""
    import build_assets

    emojis = load_reference()
    texts = [[build_assets.fold(t).decode() for t in [e["name"], *e["tags"]]] for e in emojis]
    counts = {"❤️": 5, "😍": 2, "🚀": 7}
    state = "T0\n" + "".join(f"{n} {c}\n" for c, n in counts.items())
    queries = ["a", "z", "heart", "Red H", "red ", "smiling face with", "cote d'iv", "&", "1", "zzz", "-", "flag: s",
               "woman in manual wheelchair facin", "e", "ro", "face with", "keycap: 10", "medium", ".", "tone"]
    with Session(display, state=state) as s:
        s.open()
        for query in queries:
            wanted = query.lower().rstrip()
            hits = [i for i, words in enumerate(texts) if any(wanted in w for w in words)]
            hits.sort(key=lambda i: -counts.get(emojis[i]["char"], 0))
            s.key("ctrl+u")
            s.wait(lambda: s.number("query_len") == 0, "an empty query")
            s.type(query)
            s.wait(lambda: s.number("query_len") == len(query), f"the query {query!r}")
            time.sleep(0.02)
            equal(s.results(), hits, f"results for {query!r}")
        s.key("ctrl+u")
        s.type("zzzzz")
        s.key("Return", "Down", "Up", "Left", "Right", "Tab", "Next", "Prior")
        if not s.visible():
            raise AssertionError("closed on an empty result")


def test_navigation(display):
    """Walk far past both ends and check that the selection stays valid and visible."""
    with Session(display) as s:
        s.open()
        for keys in (["Up"] * 3, ["Left"] * 3, ["Next"] * 45, ["Down"] * 12, ["Right"] * 12, ["Prior"] * 45):
            s.key(*keys)
            time.sleep(0.05)
            sel, scroll, total = s.number("sel"), s.number("scroll"), s.number("total_h")
            if not (sel < s.number("n_disp") and scroll <= total - 310):
                raise AssertionError(f"selection {sel}, scroll {scroll} of {total}")
        equal((s.number("sel"), s.number("scroll")), (0, 0), "back at the top")
        for category in [1, 2, 3, 4, 5, 6, 7, 8, 0]:
            s.key("Tab")
            time.sleep(0.02)
            rows = s.memory("cat_row", 18)
            row = struct.unpack_from("<H", rows, category * 2)[0]
            top = struct.unpack_from("<I", s.memory("rows", 512 * 8), row * 8 + 4)[0]
            equal(s.number("scroll"), top, f"scroll of category {category}")
        s.key("shift+Tab")
        s.wait(lambda: s.number("scroll") > 5000, "wrapping backwards")


def test_monitors(display):
    """The picker centres itself on the monitor under the pointer."""
    with Session(display, start=False) as s:
        s.run("xrandr", "--setmonitor", "left", "600/150x700/180+0+160", "none")
        s.run("xrandr", "--setmonitor", "right", "680/170x900/230+600+0", "none")
        s.start()
        for pointer, expected in (((10, 200), (42, 260)), ((599, 800), (42, 260)), ((600, 5), (682, 200))):
            s.run("xdotool", "mousemove", *map(str, pointer))
            s.open()
            shell = s.run("xdotool", "getwindowgeometry", "--shell", s.window()).stdout
            place = dict(line.split("=") for line in shell.split())
            equal((int(place["X"]), int(place["Y"])), expected, f"position with the pointer at {pointer}")
            s.key("Escape")
            s.closed()


def test_layouts(display):
    """Search and paste work from layouts without Latin letters."""
    keys = ["39", "45", "30", "46", "46"]  # the keys that type "skull" on a US keyboard
    with Session(display) as s:
        received = s.receiver()
        for layout in ("us,rs", "rs,us", "rs", "gr", "ru", "us"):
            s.run("setxkbmap", layout)
            time.sleep(0.15)
            s.open()
            s.key(*keys)
            s.wait(lambda: s.number("query_len") == 5, f"the query on {layout}")
            equal(s.memory("query", 5), b"skull", f"query on {layout}")
            s.key("36")
            s.closed()
            equal(s.clipboard(), "💀", f"clipboard on {layout}")
        s.wait(lambda: received()[1].startswith("💀💀"), lambda: f"pastes from us,rs and rs,us, got {received()}")
        # A letter as the shortcut must be found too.
        s.run("setxkbmap", "rs")
        s.spawn([str(BINARY), "ctrl+alt+e"])
        time.sleep(0.3)
        equal(s.children[-1].poll(), None, "a letter shortcut on a Cyrillic layout")


def test_idle(display):
    """An open picker blocks the screen locker, so it has to give up on its own."""
    with tempfile.TemporaryDirectory() as folder:
        binary = Path(folder) / "emote"
        subprocess.run(
            ["gcc", "-DIDLE_MS=3000", "-nostdlib", "-static", "-no-pie", "-Ibuild", "-Wa,-Ibuild", "-o", binary, "emote.S"],
            cwd=ROOT, check=True,
        )
        with Session(display, binary=binary) as s:
            s.open()
            s.wait(lambda: not s.visible(), "the idle timeout", 10)


def test_survives_noise(display):
    """Keymap changes, resolution changes and hundreds of opens leave it working and small."""
    with Session(display) as s:
        for _ in range(5):
            s.run("xmodmap", "-e", "keycode 94 = backslash bar")
        s.run("xrandr", "--fb", "1280x900", check=False)
        before = resident(s.picker.pid)
        for _ in range(100):
            s.key(SHORTCUT, "a", "b", "Next", "Escape")
        s.wait(lambda: not s.visible(), "closed")
        after = resident(s.picker.pid)
        if after > before + 64 or after > 1500:
            raise AssertionError(f"memory went from {before} to {after} kB")
        locked = int(re.search(r"VmLck:\s+(\d+)", Path(f"/proc/{s.picker.pid}/status").read_text())[1])
        if locked < 400:
            raise AssertionError(f"only {locked} kB locked")
        equal(s.stderr(), "", "stderr")


def resident(pid):
    return int(re.search(r"VmRSS:\s+(\d+)", Path(f"/proc/{pid}/status").read_text())[1])


def latency(display):
    """Shortcut press to changed pixel in the middle of the screen, in ms."""
    with Session(display) as s:
        return measure(s.env["DISPLAY"], [37, 133, 65], 100)


def measure(display, keycodes, rounds):
    x11, xtst = ctypes.CDLL("libX11.so.6"), ctypes.CDLL("libXtst.so.6")
    x11.XOpenDisplay.restype = x11.XGetImage.restype = ctypes.c_void_p
    x11.XDefaultRootWindow.restype = x11.XGetPixel.restype = ctypes.c_ulong
    connection = ctypes.c_void_p(x11.XOpenDisplay(display.encode()))
    root = ctypes.c_ulong(x11.XDefaultRootWindow(connection))

    def pixel():
        # Left of the search box: plain window background.
        image = ctypes.c_void_p(x11.XGetImage(connection, root, LEFT + 6, TOP + 60, 1, 1, ctypes.c_ulong(0xFFFFFF), 2))
        value = x11.XGetPixel(image, 0, 0)
        x11.XDestroyImage(image)
        return value

    def press(codes):
        for code in codes:
            xtst.XTestFakeKeyEvent(connection, code, 1, 0)
        for code in reversed(codes):
            xtst.XTestFakeKeyEvent(connection, code, 0, 0)
        x11.XFlush(connection)

    empty, times = pixel(), []
    for _ in range(rounds):
        start = time.perf_counter()
        press(keycodes)
        while pixel() == empty:
            if time.perf_counter() - start > 5:
                raise AssertionError("never appeared")
        times.append((time.perf_counter() - start) * 1000)
        time.sleep(0.03)
        press([9])
        while pixel() != empty:
            pass
        time.sleep(0.03)
    return times


def main():
    tests = [(name, fn) for name, fn in sorted(globals().items()) if name.startswith("test_")]
    wanted = sys.argv[1:]
    if wanted:
        tests = [(name, fn) for name, fn in tests if any(w in name for w in wanted)]
    # Xvfbs that race to create this directory end up without a socket in it.
    sockets = Path("/tmp/.X11-unix")
    if not sockets.exists():
        sockets.mkdir()
        sockets.chmod(0o1777)
    failed = 0
    with concurrent.futures.ThreadPoolExecutor(4) as pool:
        jobs = {pool.submit(fn, 180 + i): name for i, (name, fn) in enumerate(tests)}
        for job in concurrent.futures.as_completed(jobs):
            error = job.exception()
            print("FAIL" if error else "ok  ", jobs[job])
            if error:
                failed += 1
                traceback.print_exception(error)
    if not wanted:
        times = latency(198)
        print(f"shortcut to pixels: median {statistics.median(times):.2f} ms, worst {max(times):.2f} ms of {len(times)}")
    sys.exit(failed > 0)


if __name__ == "__main__":
    main()
