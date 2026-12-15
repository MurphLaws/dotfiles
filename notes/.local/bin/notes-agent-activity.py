#!/usr/bin/env python3
"""Hook PostToolUse de Claude Code: registra qué notas toca un agente.

Cubre las ediciones directas de archivo (Read/Write/Edit) que caigan dentro
del directorio de notas. Las llamadas al servidor MCP NO van aquí: el propio
servidor se registra, y así el panel ve también a Copilot y a cualquier otro
cliente que hable MCP, que no tienen los hooks de Claude Code.

De una y otra fuente sale el "N agents connected" del panel notes-ui.

Se registra en ~/.claude/settings.json:

    {
      "hooks": {
        "PostToolUse": [
          {
            "matcher": "Read|Write|Edit|MultiEdit|NotebookEdit",
            "hooks": [
              {
                "type": "command",
                "command": "$HOME/.local/bin/notes-agent-activity.py",
                "timeout": 5
              }
            ]
          }
        ]
      }
    }

Sin `async`, y a propósito: en una sesión `claude -p` el proceso termina antes
de que llegue a correr un hook asíncrono y no se registra nada. Síncrono son
milisegundos.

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


def resolve(tool: str, tool_input: dict) -> str | None:
    """Saca la ruta absoluta de la nota afectada, o None si no hay ninguna."""
    # Herramientas de archivo: ruta absoluta en file_path / notebook_path.
    path = tool_input.get("file_path") or tool_input.get("notebook_path")
    if path:
        return os.path.realpath(os.path.expanduser(path))

    return None


def main() -> int:
    try:
        event = json.load(sys.stdin)
    except Exception:
        return 0

    tool = event.get("tool_name", "")
    path = resolve(tool, event.get("tool_input") or {})

    if not path or not path.startswith(NOTES_DIR + os.sep) or not path.endswith(".md"):
        return 0
    if not os.path.isdir(NOTES_DIR):
        return 0

    writing = tool in FILE_WRITERS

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
