#!/usr/bin/env -S uv run --script
# /// script
# requires-python = ">=3.11"
# dependencies = ["mcp>=2"]
# ///
"""Servidor MCP sobre un directorio de notas en markdown plano.

Por qué existe, si un agente ya sabe leer archivos: porque las preguntas que
uno le hace a sus notas no son "lee este archivo", son "dame las notas activas
con la etiqueta godot" o "crea una nota en este notebook con el frontmatter
correcto". Eso con grep son cinco comandos y una plantilla que el agente tiene
que recordar; aquí es una llamada.

Por qué stdio y no un servidor HTTP con usuario y contraseña, que es lo que
hace Inkdrop: Inkdrop lo necesita porque sus notas viven en una base de datos
dentro de la app, así que hay que tener la app abierta y autenticarse contra
ella. Aquí las notas son archivos. El agente arranca este script cuando lo
necesita, lee el disco y termina. Sin puerto, sin credenciales, sin que haya
que tener nada abierto.

Estructura que asume, la misma que lee el plugin de Neovim:

    $NOTES_DIR/
      nota.md                 sin notebook
      godot/escenas.md        notebook "godot"
      godot/ui/menu.md        notebook "godot/ui", anidado
      templates/bug.md        plantillas
      .trash/                 papelera

Y el frontmatter:

    ---
    title: Arreglar el salto doble
    tags: [godot, bug]
    status: active        # none | active | onHold | completed | dropped
    pinned: false
    ---
"""

from __future__ import annotations

import os
import re
import shutil
import time
from dataclasses import dataclass, field
from pathlib import Path

from mcp.server.mcpserver import MCPServer

NOTES_DIR = Path(os.environ.get("NOTES_DIR", "~/notes-ui")).expanduser()
TEMPLATES = "templates"
TRASH = ".trash"
STATUSES = ("none", "active", "onHold", "completed", "dropped")

mcp = MCPServer("notes")


# ─────────────────────────────────────────────────────────────── frontmatter


@dataclass
class Note:
    path: Path
    title: str
    notebook: str
    tags: list[str] = field(default_factory=list)
    status: str = "none"
    pinned: bool = False
    body: str = ""
    front: list[str] = field(default_factory=list)
    mtime: float = 0.0

    def summary(self) -> dict:
        """Lo que se devuelve en un listado: sin el cuerpo, que suele ser largo."""
        return {
            "path": str(self.path.relative_to(NOTES_DIR)),
            "title": self.title,
            "notebook": self.notebook,
            "tags": self.tags,
            "status": self.status,
            "pinned": self.pinned,
            "modified": time.strftime("%Y-%m-%d %H:%M", time.localtime(self.mtime)),
        }


def _split(text: str) -> tuple[list[str], str]:
    """Separa el bloque de frontmatter del cuerpo."""
    lines = text.split("\n")
    if lines and lines[0].strip() == "---":
        for i in range(1, len(lines)):
            if lines[i].strip() == "---":
                body = "\n".join(lines[i + 1 :]).lstrip("\n")
                return lines[1:i], body
    return [], text


def _parse_tags(front: list[str]) -> list[str]:
    """Acepta las dos formas de YAML: `tags: [a, b]` y la lista con guiones."""
    tags: list[str] = []
    collecting = False
    for line in front:
        inline = re.match(r"^tags:\s*\[(.*)\]\s*$", line)
        if inline:
            return [t.strip() for t in inline.group(1).split(",") if t.strip()]
        if re.match(r"^tags:\s*$", line):
            collecting = True
            continue
        if collecting:
            item = re.match(r"^\s*-\s*(.+?)\s*$", line)
            if item:
                tags.append(item.group(1))
                continue
            collecting = False
    return tags


def _field(front: list[str], key: str) -> str | None:
    for line in front:
        m = re.match(rf"^{key}:\s*(.*)$", line)
        if m:
            return m.group(1).strip().strip('"')
    return None


def _set_field(front: list[str], key: str, value: str) -> list[str]:
    for i, line in enumerate(front):
        if re.match(rf"^{key}:", line):
            front[i] = f"{key}: {value}"
            return front
    return front + [f"{key}: {value}"]


def _read(path: Path) -> Note:
    text = path.read_text(encoding="utf-8")
    front, body = _split(text)
    title = _field(front, "title")
    if not title:
        heading = re.search(r"^#\s+(.+)$", body, re.MULTILINE)
        title = heading.group(1) if heading else path.stem.replace("-", " ").capitalize()
    relative = path.relative_to(NOTES_DIR).parent
    return Note(
        path=path,
        title=title,
        notebook="" if str(relative) == "." else str(relative),
        tags=_parse_tags(front),
        status=_field(front, "status") or "none",
        pinned=(_field(front, "pinned") or "false") == "true",
        body=body,
        front=front,
        mtime=path.stat().st_mtime,
    )


def _write(note: Note) -> None:
    lines = ["---", *note.front, "---", "", *note.body.split("\n")]
    note.path.parent.mkdir(parents=True, exist_ok=True)
    note.path.write_text("\n".join(lines).rstrip("\n") + "\n", encoding="utf-8")


def _all_notes(include_templates: bool = False) -> list[Note]:
    if not NOTES_DIR.is_dir():
        return []
    notes = []
    for path in sorted(NOTES_DIR.rglob("*.md")):
        rel = path.relative_to(NOTES_DIR)
        if any(part.startswith(".") for part in rel.parts):
            continue
        if rel.parts and rel.parts[0] == TEMPLATES and not include_templates:
            continue
        try:
            notes.append(_read(path))
        except OSError:
            continue
    notes.sort(key=lambda n: (not n.pinned, -n.mtime))
    return notes


def _resolve(path: str) -> Path:
    """Resuelve una ruta del usuario y se asegura de que cae dentro del vault."""
    candidate = (NOTES_DIR / path).expanduser().resolve()
    root = NOTES_DIR.resolve()
    if not str(candidate).startswith(str(root) + os.sep):
        raise ValueError(f"La ruta queda fuera del directorio de notas: {path}")
    return candidate


def _slug(title: str) -> str:
    s = re.sub(r"[^\w\s-]", "", title.lower())
    s = re.sub(r"[\s_]+", "-", s).strip("-")
    return s or "sin-titulo"


# ─────────────────────────────────────────────────────── consulta con filtros


def _matches(note: Note, query: str) -> bool:
    """Filtra con los cualificadores de Inkdrop.

        tag:godot status:active "doble salto" -tag:archivo

    Un término sin cualificador busca en el título y en el cuerpo. El guion
    delante de cualquier término lo excluye.
    """
    for raw in re.findall(r'-?\w+:"[^"]*"|-?\w+:\S+|-?"[^"]*"|\S+', query):
        negated = raw.startswith("-")
        term = raw[1:] if negated else raw
        key, _, value = term.partition(":")
        value = value.strip('"') if value else term.strip('"')

        if key == "tag" and value:
            hit = value in note.tags
        elif key in ("book", "notebook") and value:
            hit = note.notebook == value or note.notebook.startswith(value + "/")
        elif key == "status" and value:
            hit = note.status == value
        elif key == "title" and value:
            hit = value.lower() in note.title.lower()
        elif key == "pinned" and value:
            hit = note.pinned == (value == "true")
        else:
            needle = value.lower()
            hit = needle in note.title.lower() or needle in note.body.lower()

        if hit == negated:
            return False
    return True


# ─────────────────────────────────────────────────────────────────── tools


@mcp.tool()
def list_notes(query: str = "", limit: int = 50) -> dict:
    """Lista notas, opcionalmente filtradas.

    `query` acepta los cualificadores tag:, book:, status:, title: y pinned:,
    texto libre entre comillas para frases, y un guion delante para excluir.
    Por ejemplo: 'tag:godot status:active -tag:archivo'. Devuelve resúmenes sin
    el cuerpo; usa read_note para el contenido.
    """
    notes = [n for n in _all_notes() if not query or _matches(n, query)]
    return {
        "total": len(notes),
        "shown": min(len(notes), limit),
        "notes": [n.summary() for n in notes[:limit]],
    }


@mcp.tool()
def read_note(path: str) -> dict:
    """Devuelve una nota entera: metadatos y cuerpo. `path` es relativo al vault."""
    note = _read(_resolve(path))
    return {**note.summary(), "body": note.body}


@mcp.tool()
def create_note(
    title: str,
    notebook: str = "",
    tags: list[str] | None = None,
    body: str = "",
    status: str = "none",
    template: str = "",
) -> dict:
    """Crea una nota con el frontmatter correcto y devuelve su ruta.

    `notebook` es una ruta relativa ('godot/ui'); vacío la deja en la raíz.
    `template` es el nombre de una plantilla de templates/ cuyo cuerpo se copia
    cuando no se pasa `body`.
    """
    if status not in STATUSES:
        raise ValueError(f"status debe ser uno de {STATUSES}")
    if template and not body:
        body = _read(_resolve(f"{TEMPLATES}/{template}.md")).body

    directory = NOTES_DIR / notebook if notebook else NOTES_DIR
    base = _slug(title)
    path = directory / f"{base}.md"
    n = 2
    while path.exists():
        path = directory / f"{base}-{n}.md"
        n += 1

    tag_list = ", ".join(tags or [])
    note = Note(
        path=path,
        title=title,
        notebook=notebook,
        tags=tags or [],
        status=status,
        body=body or "",
        front=[f"title: {title}", f"tags: [{tag_list}]", f"status: {status}", "pinned: false"],
    )
    _write(note)
    return {"path": str(path.relative_to(NOTES_DIR)), "created": True}


@mcp.tool()
def update_note(
    path: str,
    body: str | None = None,
    status: str | None = None,
    pinned: bool | None = None,
    add_tags: list[str] | None = None,
    remove_tags: list[str] | None = None,
    title: str | None = None,
) -> dict:
    """Actualiza una nota. Solo toca lo que se le pasa; el resto del
    frontmatter se escribe de vuelta tal cual."""
    note = _read(_resolve(path))
    if body is not None:
        note.body = body
    if status is not None:
        if status not in STATUSES:
            raise ValueError(f"status debe ser uno de {STATUSES}")
        note.front = _set_field(note.front, "status", status)
    if pinned is not None:
        note.front = _set_field(note.front, "pinned", "true" if pinned else "false")
    if title is not None:
        note.front = _set_field(note.front, "title", title)
    if add_tags or remove_tags:
        tags = [t for t in note.tags if t not in (remove_tags or [])]
        tags += [t for t in (add_tags or []) if t not in tags]
        note.front = [l for l in note.front if not re.match(r"^tags:|^\s*-\s", l)]
        note.front = _set_field(note.front, "tags", "[" + ", ".join(tags) + "]")
    _write(note)
    return {"path": path, "updated": True}


@mcp.tool()
def trash_note(path: str) -> dict:
    """Mueve una nota a .trash/ en vez de borrarla. Nada se borra nunca."""
    note_path = _resolve(path)
    target = NOTES_DIR / TRASH / note_path.relative_to(NOTES_DIR)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        target = target.with_name(f"{target.stem}-{int(time.time())}{target.suffix}")
    shutil.move(str(note_path), str(target))
    return {"moved_to": str(target.relative_to(NOTES_DIR))}


@mcp.tool()
def list_tags() -> dict:
    """Todas las etiquetas en uso, con cuántas notas tiene cada una."""
    counts: dict[str, int] = {}
    for note in _all_notes():
        for tag in note.tags:
            counts[tag] = counts.get(tag, 0) + 1
    return {"tags": dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))}


@mcp.tool()
def list_notebooks() -> dict:
    """Los notebooks (directorios) con cuántas notas contiene cada uno,
    contando las de sus subnotebooks."""
    counts: dict[str, int] = {}
    for note in _all_notes():
        if not note.notebook:
            continue
        parts = note.notebook.split("/")
        for i in range(len(parts)):
            key = "/".join(parts[: i + 1])
            counts[key] = counts.get(key, 0) + 1
    return {"notebooks": dict(sorted(counts.items()))}


@mcp.tool()
def list_templates() -> dict:
    """Las plantillas disponibles en templates/, con su cuerpo."""
    directory = NOTES_DIR / TEMPLATES
    if not directory.is_dir():
        return {"templates": []}
    out = []
    for path in sorted(directory.glob("*.md")):
        note = _read(path)
        out.append({"name": path.stem, "title": note.title, "body": note.body})
    return {"templates": out}


if __name__ == "__main__":
    mcp.run()
