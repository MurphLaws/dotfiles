#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = []
# ///
"""Pruebas del servidor MCP de notas. Sin dependencias: habla JSON-RPC por
stdio contra el servidor real, sobre un vault temporal.

    ~/.local/share/notes-ui/tests/test_notes_mcp.py

Lo que comprueba, en orden de importancia:

  1. El aislamiento entre clientes. Una nota entregada a Copilot no se lista
     ni se lee ni se escribe desde Claude, y al revés. Sin entregar, no la ve
     nadie, y sus etiquetas y notebooks tampoco se filtran a los resúmenes.
  2. Que no se puede salir del vault ni adivinar referencias.
  3. Que crear, actualizar y mandar a la papelera funcionan y dejan el
     frontmatter correcto.
  4. Que el nombre del cliente llega al registro de actividad, que es de lo
     que vive el panel de agentes.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

SERVER = Path(__file__).resolve().parents[3] / "bin" / "notes-mcp.py"
if not SERVER.exists():  # instalado por stow
    SERVER = Path.home() / ".local/bin/notes-mcp.py"

COPILOT = "GitHub Copilot"
CLAUDE = "Claude Code"


class Server:
    """Un servidor hablando JSON-RPC por stdio, que se queda vivo hasta que
    se cierra a propósito: si se cierra stdin antes de leer, las respuestas se
    pierden y las pruebas mienten."""

    def __init__(self, vault: Path, client: str = COPILOT):
        env = {**os.environ, "NOTES_DIR": str(vault)}
        self.proc = subprocess.Popen(
            ["uv", "run", "--quiet", str(SERVER)],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            text=True,
            env=env,
            bufsize=1,
        )
        self.id = 0
        self._request(
            "initialize",
            {
                "protocolVersion": "2024-11-05",
                "capabilities": {},
                "clientInfo": {"name": client, "version": "1"},
            },
        )
        self._notify("notifications/initialized")

    def _send(self, payload: dict) -> None:
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def _notify(self, method: str) -> None:
        self._send({"jsonrpc": "2.0", "method": method})

    def _request(self, method: str, params: dict | None = None) -> dict:
        self.id += 1
        self._send({"jsonrpc": "2.0", "id": self.id, "method": method, "params": params or {}})
        while True:
            line = self.proc.stdout.readline()
            if not line:
                raise RuntimeError(f"el servidor se cerró durante {method}")
            message = json.loads(line)
            if message.get("id") == self.id:
                return message

    def call(self, tool: str, **arguments):
        """Devuelve (datos, error). El error es el texto que vería el modelo."""
        reply = self._request("tools/call", {"name": tool, "arguments": arguments})
        result = reply.get("result") or {}
        text = (result.get("content") or [{}])[0].get("text", "")
        if result.get("isError") or "error" in reply:
            return None, text or json.dumps(reply.get("error"))
        try:
            return json.loads(text), None
        except json.JSONDecodeError:
            return text, None

    def close(self) -> None:
        self.proc.stdin.close()
        self.proc.wait(timeout=10)


def write(path: Path, front: list[str], body: str = "cuerpo") -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("---\n" + "\n".join(front) + "\n---\n\n" + body + "\n", encoding="utf-8")


def main() -> int:
    vault = Path(tempfile.mkdtemp(prefix="notes-mcp-test-")).resolve()
    write(
        vault / "work" / "privada.md",
        ["title: Privada", "tags: [charter, confidencial]", "status: active", "id: aaaaaaaa"],
        "Datos que ningún agente debe ver.",
    )
    write(
        vault / "para-copilot.md",
        ["title: Para Copilot", "tags: [godot]", "status: active", "id: bbbbbbbb"],
        "Esta se entrega a Copilot.",
    )
    # El usuario copió la referencia de para-copilot.md: concesión pendiente.
    (vault / ".agent-grants.json").write_text(json.dumps({"bbbbbbbb": {"client": None, "at": 0}}))

    copilot = Server(vault, COPILOT)
    failures: list[str] = []

    def check(name: str, condition: bool, detail: str = "") -> None:
        if condition:
            print(f"  ok   {name}")
        else:
            print(f"  FALLA {name} {detail}")
            failures.append(name)

    print("Sin entregar, no existe")
    data, _ = copilot.call("list_notes")
    titles = [n["title"] for n in data["notes"]]
    check("solo se lista lo entregado", titles == ["Para Copilot"], titles)

    data, _ = copilot.call("list_tags")
    check("no filtra etiquetas del resto", "confidencial" not in data["tags"], data["tags"])

    data, _ = copilot.call("list_notebooks")
    check("no filtra notebooks del resto", "work" not in data["notebooks"], data["notebooks"])

    _, error = copilot.call("read_note", ref="note:aaaaaaaa")
    check("no deja leer una nota no entregada", error is not None and "acceso" in error)

    _, error = copilot.call("update_note", ref="note:aaaaaaaa", body="pisado")
    check("no deja escribirla", error is not None)
    check(
        "y no la tocó",
        "ningún agente debe ver" in (vault / "work" / "privada.md").read_text(),
    )

    print("\nReclamar y aislar entre clientes")
    data, error = copilot.call("read_note", ref="note:bbbbbbbb")
    check("Copilot reclama la nota pendiente", error is None and "Esta se entrega" in data["body"], error)
    grants = json.loads((vault / ".agent-grants.json").read_text())
    check("la concesión queda a su nombre", grants["bbbbbbbb"]["client"] == COPILOT, grants)

    claude = Server(vault, CLAUDE)
    _, error = claude.call("read_note", ref="note:bbbbbbbb")
    check("Claude NO puede leer la nota de Copilot", error is not None, error)
    data, _ = claude.call("list_notes")
    check("ni le aparece en el listado", data["notes"] == [], data["notes"])
    data, _ = claude.call("list_tags")
    check("ni sus etiquetas", data["tags"] == {}, data["tags"])

    print("\nReferencias que no valen")
    for attempt in ("note:cccccccc", "cccccccc", "note:../../etc/hosts", "work/privada.md", "note:ZZZZ"):
        _, error = copilot.call("read_note", ref=attempt)
        check(f"rechaza {attempt}", error is not None)

    print("\nCrear, actualizar, papelera")
    data, error = claude.call(
        "create_note", title="Creada por Claude", notebook="inbox", tags=["a", "b"], status="active"
    )
    check("crea", error is None and data["created"], error)
    ref = data["ref"] if data else None
    created = vault / data["path"] if data else None
    if created:
        text = created.read_text()
        check("la nota creada lleva id", "id: " in text)
        check("con el frontmatter correcto", "tags: [a, b]" in text and "status: active" in text)

        grants = json.loads((vault / ".agent-grants.json").read_text())
        mine = [g for k, g in grants.items() if g.get("client") == CLAUDE]
        check("y queda a nombre de quien la creó", len(mine) == 1, grants)

        _, error = copilot.call("read_note", ref=ref)
        check("Copilot no ve la nota que creó Claude", error is not None)

        _, error = claude.call("update_note", ref=ref, body="reescrito", add_tags=["c"])
        check("actualiza", error is None, error)
        text = created.read_text()
        check("el cuerpo cambió", "reescrito" in text)
        check("las etiquetas se fusionan", "tags: [a, b, c]" in text, text.splitlines()[:7])

        moved, error = claude.call("trash_note", ref=ref)
        check("a la papelera", error is None and not created.exists(), error)
        check("y aparece en .trash", moved and (vault / moved["moved_to"]).exists())

    print("\nRegistro de actividad")
    log = vault / ".agent-activity.jsonl"
    check("el servidor registra solo", log.exists())
    if log.exists():
        entries = [json.loads(l) for l in log.read_text().splitlines() if l.strip()]
        clients = {e["client"] for e in entries}
        actions = {e["action"] for e in entries}
        check("distingue los dos clientes", clients == {COPILOT, CLAUDE}, clients)
        check("distingue leer de escribir", actions == {"read", "write"}, actions)
        check("no registra lo denegado", all("privada" not in e["path"] for e in entries))

    copilot.close()
    claude.close()
    shutil.rmtree(vault, ignore_errors=True)

    print()
    if failures:
        print(f"{len(failures)} comprobaciones fallidas: {', '.join(failures)}")
        return 1
    print("notes-mcp: todas las comprobaciones pasaron")
    return 0


if __name__ == "__main__":
    sys.exit(main())
