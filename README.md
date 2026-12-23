# emote-asm

A tiny emoji picker for Linux on X11, written entirely in x86-64 assembly. Press a shortcut, type a few letters, press Enter, and the emoji is pasted into the app you were using.

<p align="center">
  <img width="400" src="images/screenshot-light.png" alt="The picker in light mode">
  <img width="400" src="images/screenshot-dark.png" alt="Search results in dark mode">
</p>

It is a rewrite of [Emote](https://github.com/tom-james-watson/Emote), which uses Python and GTK. This version is one static binary that talks to the kernel and the X server directly. It links no libraries, not even libc.

| | Emote 5.2.1 | emote-asm |
| --- | --- | --- |
| Shortcut to pixels, median on Xvfb | 56 ms | 0.4 ms |
| Memory | 1.1 GB on the computer that prompted this rewrite, after 27 days | 0.6 MB |

On that computer the original had become very slow to open, because its memory had been swapped to disk. This one locks the 520 kB it needs to open, so it cannot be swapped out.

## Who wrote this

**An AI did.** Claude Opus 5.6, a model by Anthropic, wrote the assembly, build scripts, tests and this README in Claude Code, at the request of [panta82](https://github.com/panta82). The design, emoji data and icons come from Emote, by Tom Watson and contributors.

Nobody has done an independent security review. While open, the program holds your keyboard and mouse, and it writes to your clipboard. Read the source before you trust it. The whole program is [emote.S](emote.S).

## Caveats

1. **X11 only.** There is no Wayland support. Under XWayland the shortcut works only while an X11 window has focus, and the systemd service does not start at all.
2. **x86-64 only.**
3. **No HiDPI scaling.** The window is always 515 by 500 pixels, so it is tiny on a scaled 4K screen.
4. **Search is in English.** On layouts without Latin letters, such as Cyrillic, the letter keys work as on a US keyboard.
5. **Pasting sends Ctrl+V.** Most terminals expect Ctrl+Shift+V. The emoji is on the clipboard there, so paste it yourself.
6. **Other shortcuts are blocked while it is open,** including the screen lock. It closes itself after a minute without input.
7. **Local displays with 24-bit colour only,** so no `ssh -X`.
8. **Little tested.** It has been used on one computer, with Ubuntu 26.04 and KDE Plasma. The packages were also tried in Debian 13 and Fedora 43 containers, and the automated tests run on virtual X servers.

These parts of Emote are missing: preferences, statistics and shortcut dialogs, emoji size, choice of emoji font, window resizing, following the desktop theme, and restoring the previous clipboard.

## Install

Download a file from the [releases page](https://github.com/panta82/emote-asm/releases).

**Debian, Ubuntu and derivatives**

```bash
sudo apt install ./emote-asm_*_amd64.deb
systemctl --user enable --now emote-asm
```

**Fedora, openSUSE and derivatives**

```bash
sudo dnf install ./emote-asm-*.x86_64.rpm
systemctl --user enable --now emote-asm
```

**Anything else, without root**

```bash
tar xf emote-asm-*-x86_64.tar.gz
./emote-asm-*-x86_64/install.sh
```

`install.sh --uninstall` removes it again. You can also run the `emote-asm` binary on its own.

The service starts with `graphical-session.target`, which GNOME and KDE Plasma provide. On a desktop or window manager without it, add `emote-asm` to the autostart list instead.

## Use

The shortcut is `Ctrl+Super+Space`.

| Key | Action |
| --- | --- |
| Letters | Search names and tags, most used first |
| Arrows, Page Up, Page Down | Move |
| Enter or click | Paste and close |
| Shift+Enter, Shift+click or right click | Add to the selection and stay open |
| Tab, Shift+Tab | Next or previous category |
| Ctrl+0 to Ctrl+5 | Skin tone, remembered |
| Ctrl+U, Ctrl+Backspace | Clear the search |
| Escape, the shortcut, or a click outside | Close |

To change the shortcut or use the dark palette, create `~/.config/emote-asm.conf` and run `systemctl --user restart emote-asm`. You can list up to four shortcuts.

```ini
EMOTE_ARGS=--dark ctrl+alt+e ctrl+super+space
```

Without systemd, pass the same options on the command line. Recent emojis are stored in `~/.local/share/emote-asm/state`.

## Build

On Debian or Ubuntu:

```bash
sudo apt install gcc make python3-pil python3-gi gir1.2-gdkpixbuf-2.0 librsvg2-common fonts-noto-core
make            # build/emote-asm
make install    # for the current user
```

`make test` also needs `xvfb xdotool xclip gir1.2-gtk-3.0 x11-xserver-utils x11-xkb-utils`. `make dist` builds the tarball, deb and rpm, and needs `rpm`.

```text
emote.S                          # the program
tools/build_assets.py            # emoji images, letters and search index, made at build time
tools/update_emojis.py           # refreshes static/emojis.csv from OpenMoji
tools/import_upstream_state.py   # copies recent emojis over from Emote
tests/test_emote.py              # end-to-end tests on private X servers
packaging/                       # deb, rpm and tarball
```

Python runs only at build time. The binary is about 16 MB because it contains every emoji as raw pixels. The machine code is about 10 kB.

### How it opens so fast

The picture for the next opening is drawn into a pixmap on the X server when the window closes. Opening sends a single `write()` that moves the window to the monitor under the pointer, maps it, copies the pixmap in, and grabs the keyboard and pointer. The window bypasses the window manager, and the other app never loses focus, so pasting needs no delay.

## License

[GPL-3.0-or-later](LICENSE.md), like the original. The binary also contains work from [Noto](https://github.com/notofonts) (OFL-1.1), [OpenMoji](https://openmoji.org/) (CC BY-SA 4.0) and [Lucide](https://lucide.dev/) (ISC and MIT). See [packaging/copyright](packaging/copyright).
