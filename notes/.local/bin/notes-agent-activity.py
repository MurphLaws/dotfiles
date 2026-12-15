#!/usr/bin/env python3
"""Hook PostToolUse de Claude Code: registra qué notas toca un agente.

Convierte cada Read/Write/Edit y cada llamada al servidor MCP `notes` que caiga
dentro del directorio de notas en una línea JSON en
<dir>/.agent-activity.jsonl. De ahí sale el "N agents connected" del panel
notes-ui en Neovim, con qué leyó y qué escribió cada sesión.

Se registra en ~/.claude/settings.json:

    {
      "hooks": {
        "PostToolUse": [
          {
            "matcher": "Read|Write|Edit|MultiEdit|NotebookEdit|mcp__notes__.*",
            "hooks": [
              {
                "type": "command",
                "command": "$HOME/.local/bin/notes-agent-activity.py",
                "timeout": 5,
                "async": true
              }
            ]
          }
        ]
      }
    }

NOTES_UI_DIR cambia el directorio vigilado (por defecto ~/notes-ui). Para las
llamadas fuera de ese directorio no escribe nada y sale con 0, así que nunca
estorba al trabajo normal.
"""

import json
import os
import sys
import time

NOTES_DIR = os.path.realpath(os.path.expanduser(os.environ.get("NOTES_UI_DIR", "~/notes-ui")))
LOG = os.path.join(NOTES_DIR, ".agent-activity.jsonl")

# Herramientas de archivo que escriben, frente a las que solo leen.
FILE_WRITERS = {"Write", "Edit", "MultiEdit", "NotebookEdit"}
# Herramientas del MCP de notas que escriben.
MCP_WRITERS = {"create_note", "update_note", "trash_note"}


def resolve(tool: str, tool_input: dict) -> str | None:
    """Saca la ruta absoluta de la nota afectada, o None si no hay ninguna."""
    # Herramientas de archivo: ruta absoluta en file_path / notebook_path.
    path = tool_input.get("file_path") or tool_input.get("notebook_path")
    if path:
        return os.path.realpath(os.path.expanduser(path))

    # Herramientas del MCP: `path` es relativa al vault.
    if tool.startswith("mcp__notes__"):
        relative = tool_input.get("path")
        if relative:
            return os.path.realpath(os.path.join(NOTES_DIR, relative))
    return None


def main() -> int:
    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0

    tool = event.get("tool_name", "")
    path = resolve(tool, event.get("tool_input") or {})

    # create_note no recibe la ruta, la devuelve: se saca del resultado.
    if path is None and tool == "mcp__notes__create_note":
        response = event.get("tool_response") or {}
        created = response.get("path") if isinstance(response, dict) else None
        if created:
            path = os.path.realpath(os.path.join(NOTES_DIR, created))

    if not path or not path.startswith(NOTES_DIR + os.sep) or not path.endswith(".md"):
        return 0
    if not os.path.isdir(NOTES_DIR):
        return 0

    bare = tool.removeprefix("mcp__notes__")
    writing = tool in FILE_WRITERS or bare in MCP_WRITERS

    entry = {
        "ts": int(time.time()),
        "session": (event.get("session_id") or "unknown")[:8],
        "client": os.environ.get("NOTES_UI_CLIENT", "Claude Code"),
        "action": "write" if writing else "read",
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
