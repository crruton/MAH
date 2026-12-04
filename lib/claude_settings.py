#!/usr/bin/env python3
"""Add or remove the MAH hooks in a Claude Code settings.json.

  claude_settings.py add    <settings.json> <guard.sh> [<collect-tool-errors.sh>]
  claude_settings.py remove <settings.json>
  claude_settings.py show   <settings.json>
  claude_settings.py codex  <hooks.json> <bash> <guard.sh>      Codex CLI: one PreToolUse entry

Codex CLI reads the same hook format from $CODEX_HOME/hooks.json (~/.codex/hooks.json). Its command runs
in cmd.exe on Windows, so the entry names bash by its full path: a bare "bash" can start WSL (B22).

Other hooks and keys of the file stay as they are. Our entries are the hook commands
that contain "/harness/hooks/". `add` writes a backup next to the file first and does
nothing when our entries are already there.
"""
import datetime as dt
import json
import shutil
import sys
from pathlib import Path

MARK = "/harness/hooks/"


def load(p: Path) -> dict:
    return json.loads(p.read_text(encoding="utf-8")) if p.exists() and p.stat().st_size else {}


def save(p: Path, data: dict) -> None:
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8", newline="\n")


def ours(entry: dict) -> bool:
    return any(MARK in (h.get("command") or "").replace("\\", "/") for h in entry.get("hooks", []))


def add(p: Path, guard: str, collector: str = "", session_end: str = "", session_start: str = "") -> int:
    data = load(p)
    if p.exists():
        shutil.copy2(p, p.with_name(f"{p.name}.bak-harness-{dt.datetime.now():%Y%m%d-%H%M%S}"))
    hooks = data.setdefault("hooks", {})
    want = [("PreToolUse", "Bash|Read|Edit|MultiEdit|Write|NotebookEdit", guard)]
    if collector and collector != "-":
        want.append(("PostToolUse", "*", collector))
    if session_end:  # --auto-evolve
        want += [("SessionEnd", "*", session_end), ("SessionStart", "*", session_start)]
    added = 0
    for event, matcher, script in want:
        lst = hooks.setdefault(event, [])
        mine = [e for e in lst if ours(e) and script.split("/")[-1] in json.dumps(e)]
        if mine:
            for e in mine:  # an upgrade keeps the entry and gets the new matcher
                e["matcher"] = matcher
            continue
        lst.append({"matcher": matcher, "hooks": [{"type": "command", "command": f'bash "{script}"', "timeout": 60 if event == "SessionEnd" else 10}]})
        added += 1
    save(p, data)
    print(f"{p}: {added} hook entries added")
    return 0


def codex(p: Path, bash: str, guard: str) -> int:
    data = load(p)
    if p.exists():
        shutil.copy2(p, p.with_name(f"{p.name}.bak-harness-{dt.datetime.now():%Y%m%d-%H%M%S}"))
    cmd = f'"{bash}" "{guard}"'
    lst = data.setdefault("hooks", {}).setdefault("PreToolUse", [])
    mine = [e for e in lst if ours(e)]
    entry = {"matcher": "Bash|apply_patch", "hooks": [{"type": "command", "command": cmd, "commandWindows": cmd, "timeout": 10}]}
    if mine:  # an upgrade keeps one entry with the new command
        lst[lst.index(mine[0])] = entry
        for e in mine[1:]:
            lst.remove(e)
    else:
        lst.append(entry)
    save(p, data)
    print(f"{p}: MAH PreToolUse hook {'updated' if mine else 'added'}. Codex runs a new hook only after you trust it: run /hooks in Codex")
    return 0


def remove(p: Path) -> int:
    data = load(p)
    hooks = data.get("hooks", {})
    removed = 0
    for event in list(hooks):
        keep = [e for e in hooks[event] if not ours(e)]
        removed += len(hooks[event]) - len(keep)
        if keep:
            hooks[event] = keep
        else:
            del hooks[event]
    if not hooks and "hooks" in data:
        del data["hooks"]
    if removed:
        save(p, data)
    print(f"{p}: {removed} hook entries removed")
    return 0


def show(p: Path) -> int:
    for event, lst in load(p).get("hooks", {}).items():
        for e in lst:
            if ours(e):
                print(event, e.get("matcher"), e["hooks"][0]["command"])
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 3 or sys.argv[1] not in ("add", "remove", "show", "codex"):
        sys.exit(__doc__)
    cmd, path = sys.argv[1], Path(sys.argv[2])
    sys.exit({"add": lambda: add(path, *sys.argv[3:7]), "remove": lambda: remove(path), "show": lambda: show(path),
              "codex": lambda: codex(path, *sys.argv[3:5])}[cmd]())
