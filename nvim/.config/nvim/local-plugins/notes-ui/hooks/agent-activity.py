#!/usr/bin/env python3
"""Claude Code PostToolUse hook: log note reads and writes for notes-ui.

It turns every Read/Write/Edit that lands inside the notes directory into one
JSON line in <dir>/.agent-activity.jsonl, which is what fills the "N agents
connected" section in the panel's sidebar.

Register it in ~/.claude/settings.json:

    {
      "hooks": {
        "PostToolUse": [
          {
            "matcher": "Read|Write|Edit|MultiEdit|NotebookEdit",
            "hooks": [
              {
                "type": "command",
                "command": "python3 ~/.config/nvim/local-plugins/notes-ui/hooks/agent-activity.py"
              }
            ]
          }
        ]
      }
    }

Set NOTES_UI_DIR if the notes live somewhere other than ~/notes-ui. The hook
writes nothing and exits 0 for tool calls outside that directory, so it never
gets in the way of normal work.
"""

import json
import os
import sys
import time

NOTES_DIR = os.path.realpath(os.path.expanduser(os.environ.get("NOTES_UI_DIR", "~/notes-ui")))
LOG = os.path.join(NOTES_DIR, ".agent-activity.jsonl")
WRITERS = {"Write", "Edit", "MultiEdit", "NotebookEdit"}


def main() -> int:
    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0

    tool_input = event.get("tool_input") or {}
    path = tool_input.get("file_path") or tool_input.get("notebook_path")
    if not path:
        return 0

    path = os.path.realpath(os.path.expanduser(path))
    if not path.startswith(NOTES_DIR + os.sep) or not path.endswith(".md"):
        return 0
    if not os.path.isdir(NOTES_DIR):
        return 0

    tool = event.get("tool_name", "")
    entry = {
        "ts": int(time.time()),
        "session": (event.get("session_id") or "unknown")[:8],
        "client": os.environ.get("NOTES_UI_CLIENT", "Claude Code"),
        "action": "write" if tool in WRITERS else "read",
        "path": path,
    }

    try:
        with open(LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry) + "\n")
    except OSError:
        pass
    return 0


if __name__ == "__main__":
    sys.exit(main())
