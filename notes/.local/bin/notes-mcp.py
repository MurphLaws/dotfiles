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
    id: 3f9a2c71          # la referencia con la que se entrega la nota
    ---

ALCANCE. Por defecto este servidor no ve nada. El usuario entrega una nota
copiando su referencia (`y` en el panel de Neovim) y pegándola en el chat del
agente: esa referencia ES el permiso. El primer cliente que la usa se queda
con la nota, y a partir de ahí ningún otro puede leerla ni escribirla — una
nota entregada a Copilot es invisible para Claude, y al revés. El usuario la
recupera con `x`.

Las concesiones viven en <vault>/.agent-grants.json, indexadas por el `id` de
la nota, así que sobreviven a renombrados y mudanzas:

    { "3f9a2c71": { "client": null, "at": 1797372954 } }

`client: null` es una concesión pendiente, esperando al primer cliente. Una
vez reclamada guarda el nombre que ese cliente reportó al conectarse.

Las notas que crea el propio agente quedan a su nombre: no había nada privado
que proteger.
"""

from __future__ import annotations

import json
import os
import re
import random
import shutil
import time
from dataclasses import dataclass, field
from pathlib import Path

from mcp.server.mcpserver import Context, MCPServer
from mcp.server.mcpserver.exceptions import ToolError

# .resolve() no es cosmético: en macOS /tmp es un enlace a /private/tmp, y un
# vault en una ruta enlazada (un dotfiles con stow, por ejemplo) rompería todos
# los relative_to si las dos rutas no están resueltas de la misma forma.
NOTES_DIR = Path(os.environ.get("NOTES_DIR", "~/notes-ui")).expanduser().resolve()
TEMPLATES = "templates"
TRASH = ".trash"
ACTIVITY_LOG = ".agent-activity.jsonl"
GRANTS = ".agent-grants.json"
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
    note_id: str | None = None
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
            "ref": f"note:{self.note_id}" if self.note_id else None,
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
        note_id=_field(front, "id"),
        body=body,
        front=front,
        mtime=path.stat().st_mtime,
    )


# ───────────────────────────────────────────────────── contexto con @path
#
# Dentro de una nota, `@src/model.py` o `@docs/` nombra un archivo o una
# carpeta que el usuario quiere que el agente mire. No hace falta ampliar las
# concesiones para eso: la nota ya está concedida y los archivos los lee el
# propio agente con sus herramientas. Aquí solo se resuelven las rutas, que es
# lo que el agente no puede adivinar.
#
# Se resuelven contra la raíz del repo cuando el vault es el `.notes` de uno,
# que es el caso en el que esto importa: una nota dentro del repo habla del
# repo en los términos del repo.

AT_REF = re.compile(r"(?<![\w`/])@([~./][^\s`,;)\]]*|[\w.-]+/[^\s`,;)\]]*|[\w-]+\.[\w-]+)")


def _context_root() -> Path:
    return NOTES_DIR.parent if NOTES_DIR.name == ".notes" else NOTES_DIR


def _context(body: str) -> list[dict]:
    root, out, seen = _context_root(), [], set()
    for match in AT_REF.finditer(body):
        raw = match.group(1)
        if raw in seen:
            continue
        seen.add(raw)
        path = Path(raw).expanduser()
        if not path.is_absolute():
            path = root / path
        try:
            path = path.resolve()
        except OSError:
            continue
        out.append(
            {
                "ref": f"@{raw}",
                "path": str(path),
                "exists": path.exists(),
                "kind": "dir" if path.is_dir() else "file" if path.is_file() else None,
            }
        )
    return out


def _write(note: Note) -> None:
    lines = ["---", *note.front, "---", "", *note.body.split("\n")]
    note.path.parent.mkdir(parents=True, exist_ok=True)
    note.path.write_text("\n".join(lines).rstrip("\n") + "\n", encoding="utf-8")


def _on_disk(include_templates: bool = False) -> list[Note]:
    """Todas las notas del vault. Solo para uso interno: nada que salga de
    aquí llega al cliente sin pasar antes por el filtro de concesiones."""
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
            note = _read(path)
        except (OSError, ValueError):
            continue
        notes.append(note)
    notes.sort(key=lambda n: (not n.pinned, -n.mtime))
    return notes


def _visible(client: str) -> list[Note]:
    """Las notas que este cliente puede ver: las que tiene concedidas y las
    pendientes de reclamar. Ni una más."""
    allowed = _granted_ids(client)
    return [n for n in _on_disk() if n.note_id and n.note_id in allowed]


def _resolve(path: str) -> Path:
    """Resuelve una ruta del usuario y se asegura de que cae dentro del vault.
    Es la barrera contra `../../.ssh/id_rsa` y contra los enlaces que apunten
    fuera: se compara después de resolver, no antes."""
    candidate = (NOTES_DIR / path).expanduser().resolve()
    if candidate != NOTES_DIR and not str(candidate).startswith(str(NOTES_DIR) + os.sep):
        raise ValueError(f"La ruta queda fuera del directorio de notas: {path}")
    return candidate


def _grants() -> dict:
    path = NOTES_DIR / GRANTS
    if not path.is_file():
        return {}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except (OSError, json.JSONDecodeError):
        return {}


def _write_grants(grants: dict) -> None:
    try:
        (NOTES_DIR / GRANTS).write_text(json.dumps(grants, indent=2) + "\n", encoding="utf-8")
    except OSError:
        pass


def _claim(note_id: str, client: str) -> bool:
    """¿Puede este cliente tocar esta nota?

    Una concesión pendiente (client: null) la reclama el primero que la
    presenta y queda atada a él. Una ya reclamada solo vale para su dueño. Sin
    concesión no hay acceso: es el caso por defecto.
    """
    grants = _grants()
    grant = grants.get(note_id)
    if not isinstance(grant, dict):
        return False
    holder = grant.get("client")
    if holder is None:
        grant["client"] = client
        grant["claimed_at"] = int(time.time())
        grants[note_id] = grant
        _write_grants(grants)
        return True
    return holder == client


def _granted_ids(client: str) -> set[str]:
    """Los ids que este cliente puede ver: los suyos y los que están libres."""
    out = set()
    for note_id, grant in _grants().items():
        if isinstance(grant, dict) and grant.get("client") in (None, client):
            out.add(note_id)
    return out


class AccessDenied(ToolError):
    """La nota existe pero no se le ha dado acceso al agente. Hereda de
    ToolError para que el texto llegue al modelo: el SDK se traga el mensaje
    de cualquier excepción que no sea suya."""


def _open(ref: str, client: str) -> Note:
    """Resuelve una referencia (`note:3f9a2c71`, el id pelado, o la ruta de una
    plantilla) comprobando el permiso.

    El mensaje de error es el mismo exista la nota o no, y tanto si la tiene
    otro cliente como si no la tiene nadie: un agente no puede averiguar qué
    hay en el vault, ni quién más está trabajando en él, probando referencias.
    """
    denied = AccessDenied(
        f"No tienes acceso a «{ref}». Puede que no exista, que no te la hayan "
        "entregado, o que sea de otro agente. Pídele al usuario que la abra en "
        "el panel de Neovim y pulse y para darte su referencia."
    )

    # Las plantillas son andamiaje, no contenido: se sirven por ruta.
    if ref.startswith(f"{TEMPLATES}/") or ref.startswith(f"{TEMPLATES}\\"):
        resolved = _resolve(ref)
        if resolved.is_file():
            return _read(resolved)
        raise denied

    note_id = ref[5:] if ref.startswith("note:") else ref
    if not re.fullmatch(r"[0-9a-f]{8}", note_id):
        raise denied
    if not _claim(note_id, client):
        raise denied
    for note in _on_disk():
        if note.note_id == note_id:
            return note
    raise denied


def _log(client: str, action: str, path: Path) -> None:
    """Deja constancia en <vault>/.agent-activity.jsonl, que es de donde sale
    el panel de actividad del plugin. Lo escribe el propio servidor, no un
    hook del cliente, para que funcione igual con Claude Code, con Copilot o
    con cualquier otro que hable MCP."""
    if not NOTES_DIR.is_dir():
        return
    entry = {
        "ts": int(time.time()),
        "session": f"mcp{os.getpid():06d}"[:8],
        "client": client,
        "action": action,
        "path": str(path),
    }
    try:
        with open(NOTES_DIR / ACTIVITY_LOG, "a", encoding="utf-8") as fh:
            fh.write(json.dumps(entry) + "\n")
    except OSError:
        pass


def _client(ctx: Context) -> str:
    """El nombre que reporta el cliente al conectarse: 'Claude Code',
    'GitHub Copilot'… Si no llega, NOTES_UI_CLIENT, y si tampoco, 'agent'."""
    # El SDK expone los params en snake_case (client_info), aunque por el cable
    # viajen en camelCase. Se prueban las dos por si cambia entre versiones.
    for get in (
        lambda: ctx.session.client_params.client_info,
        lambda: ctx.session.client_params.clientInfo,
    ):
        try:
            info = get()
        except Exception:
            continue
        name = getattr(info, "title", None) or getattr(info, "name", None)
        if name:
            return name
    return os.environ.get("NOTES_UI_CLIENT", "agent")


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
def list_notes(*, ctx: Context, query: str = "", limit: int = 50) -> dict:
    """Lista las notas a las que tienes acceso, opcionalmente filtradas.

    `query` acepta los cualificadores tag:, book:, status:, title: y pinned:,
    texto libre entre comillas para frases, y un guion delante para excluir.
    Por ejemplo: 'tag:godot status:active -tag:archivo'. Devuelve resúmenes sin
    el cuerpo; usa read_note para el contenido.

    Solo salen las notas con acceso concedido. Si esperabas una y no aparece,
    no la busques por otra vía: pídele al usuario que la comparta.
    """
    notes = [n for n in _visible(_client(ctx)) if not query or _matches(n, query)]
    return {
        "total": len(notes),
        "shown": min(len(notes), limit),
        "notes": [n.summary() for n in notes[:limit]],
        "note": (
            "Solo se listan las notas que te han entregado. Si falta alguna, "
            "pídele al usuario su referencia (tecla y en el panel)."
        ),
    }


@mcp.tool()
def read_note(*, ctx: Context, ref: str) -> dict:
    """Devuelve una nota entera: metadatos, cuerpo y su contexto.

    `ref` es la referencia que te dio el usuario (`note:3f9a2c71`). Falla si no
    te la han entregado o si la tiene otro agente.

    `context` son los `@ruta` que aparecen en el cuerpo, ya resueltos a rutas
    absolutas: archivos y carpetas que el usuario quiere que mires para
    trabajar esta nota. Léelos con tus propias herramientas antes de ponerte;
    si `exists` es false, dilo en vez de inventarte el contenido.
    """
    client = _client(ctx)
    note = _open(ref, client)
    _log(client, "read", note.path)
    return {**note.summary(), "body": note.body, "context": _context(note.body)}


@mcp.tool()
def create_note(
    *,
    ctx: Context,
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

    Las notas que creas quedan a tu nombre: son tuyas, no había nada privado
    que proteger. El usuario puede recuperarlas con `x` en el panel.
    """
    if status not in STATUSES:
        raise ValueError(f"status debe ser uno de {STATUSES}")
    if template and not body:
        body = _open(f"{TEMPLATES}/{template}.md", _client(ctx)).body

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
        note_id=f"{random.getrandbits(32):08x}",
    )
    note.front = [
        f"title: {title}",
        f"tags: [{tag_list}]",
        f"status: {status}",
        "pinned: false",
        f"id: {note.note_id}",
    ]
    _write(note)

    # La nota nace a nombre de quien la crea: no había nada privado que
    # proteger, y sin esto el agente no podría ni releer lo que acaba de
    # escribir.
    client = _client(ctx)
    grants = _grants()
    grants[note.note_id] = {"client": client, "at": int(time.time())}
    _write_grants(grants)
    _log(client, "write", note.path)
    return {
        "ref": f"note:{note.note_id}",
        "path": str(path.relative_to(NOTES_DIR)),
        "created": True,
    }


@mcp.tool()
def update_note(
    *,
    ctx: Context,
    ref: str,
    body: str | None = None,
    append: str | None = None,
    status: str | None = None,
    pinned: bool | None = None,
    add_tags: list[str] | None = None,
    remove_tags: list[str] | None = None,
    title: str | None = None,
) -> dict:
    """Actualiza una nota. Solo toca lo que se le pasa; el resto del
    frontmatter se escribe de vuelta tal cual. `ref` es la referencia que te
    dio el usuario. Falla si no te la han entregado o si la tiene otro
    agente.

    `body` reemplaza el cuerpo entero; `append` lo alarga por el final sin
    tener que releer la nota. Los dos a la vez es un error."""
    client = _client(ctx)
    note = _open(ref, client)
    if body is not None and append is not None:
        raise ValueError("pasa body o append, no los dos")
    if body is not None:
        note.body = body
    if append is not None:
        note.body = note.body.rstrip("\n") + "\n\n" + append.strip("\n") + "\n"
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
    _log(client, "write", note.path)
    return {"ref": ref, "updated": True}


@mcp.tool()
def trash_note(*, ctx: Context, ref: str) -> dict:
    """Mueve una nota a .trash/ en vez de borrarla. Nada se borra nunca.
    Falla si no te han entregado esa nota."""
    client = _client(ctx)
    note_path = _open(ref, client).path
    target = NOTES_DIR / TRASH / note_path.relative_to(NOTES_DIR)
    target.parent.mkdir(parents=True, exist_ok=True)
    if target.exists():
        target = target.with_name(f"{target.stem}-{int(time.time())}{target.suffix}")
    shutil.move(str(note_path), str(target))
    _log(client, "write", note_path)
    return {"moved_to": str(target.relative_to(NOTES_DIR))}


@mcp.tool()
def list_tags(*, ctx: Context) -> dict:
    """Las etiquetas de las notas que te han entregado, con su recuento. Las
    del resto del vault no aparecen: el nombre de una etiqueta ya dice algo de
    lo que hay dentro."""
    counts: dict[str, int] = {}
    for note in _visible(_client(ctx)):
        for tag in note.tags:
            counts[tag] = counts.get(tag, 0) + 1
    return {"tags": dict(sorted(counts.items(), key=lambda kv: (-kv[1], kv[0])))}


@mcp.tool()
def list_notebooks(*, ctx: Context) -> dict:
    """Los notebooks de las notas que te han entregado, con su recuento.
    Igual que con las etiquetas, los del resto del vault no se listan."""
    counts: dict[str, int] = {}
    for note in _visible(_client(ctx)):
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
