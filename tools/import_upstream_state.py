#!/usr/bin/env python3
"""Carry recent emojis, usage counts and skin tone over from the Python Emote.

Usage: import_upstream_state.py [USER_DATA_DB]

Defaults to the snap's database, then ~/.local/share/Emote. Reads a copy, so the
original is never touched. Refuses to overwrite an existing state file.
"""

import os
import shelve
import shutil
import sys
import tempfile
from pathlib import Path

from build_assets import load_emojis

HOME = Path.home()
SOURCES = [HOME / "snap/emote/current/.local/share/Emote/user_data.db", HOME / ".local/share/Emote/user_data.db"]
TARGET = Path(os.environ.get("XDG_DATA_HOME") or HOME / ".local/share") / "emote-asm/state"


def main():
    if TARGET.exists():
        raise SystemExit(f"{TARGET} already exists, not overwriting it")
    sources = [Path(p) for p in sys.argv[1:]] or SOURCES
    source = next((p for p in sources if p.exists()), None)
    if source is None:
        raise SystemExit("No Emote database found")
    with tempfile.TemporaryDirectory() as folder:
        shutil.copy(source, Path(folder) / "user_data.db")
        with shelve.open(str(Path(folder) / "user_data"), "r") as db:
            recent = db.get("recent_emojis", [])
            counts = db.get("emoji_usage_counts", {})
            tone = db.get("skintone_index", 0)

    known = {e["char"].replace("\ufe0f", ""): e["char"] for e in load_emojis()}
    order = list(dict.fromkeys(c.replace("\ufe0f", "") for c in [*recent, *counts]))
    lines = [f"{counts.get(char, 0)} {known[char]}\n" for char in order if char in known]
    TARGET.parent.mkdir(parents=True, exist_ok=True)
    TARGET.write_text(f"T{tone}\n" + "".join(lines))
    print(f"Imported {len(lines)} emojis from {source}")


if __name__ == "__main__":
    main()
