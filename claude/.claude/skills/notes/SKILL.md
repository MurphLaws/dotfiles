---
name: notes
description: Cómo escribir y organizar las notas de Nicolás, que viven como markdown plano en ~/notes-ui y se leen con las herramientas del servidor MCP `notes` y con el panel notes-ui de Neovim. Úsala siempre que vayas a crear, editar u organizar una nota de ese directorio, o cuando el usuario hable de "mis notas", un notebook, una etiqueta o un estado.
---

# Notas

Las notas son archivos `.md` en `~/notes-ui`. No hay base de datos: el
directorio **es** el estado. El panel de Neovim y el servidor MCP leen lo
mismo, así que cualquier cosa que escribas aparece en la UI al instante.

## Dónde vive cada cosa

```
~/notes-ui/
  nota-suelta.md          sin notebook
  godot/escenas.md        notebook "godot"
  godot/ui/menu.md        notebook "godot/ui", anidado
  templates/bug-fix.md    plantillas
  .trash/                 papelera: nada se borra, se mueve aquí
```

El notebook **es** el directorio. Para mover una nota de notebook se mueve el
archivo; no hay campo que cambiar.

## Frontmatter

Toda nota empieza con este bloque. `update_note` lo reescribe conservando
cualquier campo extra que ya tuviera.

```yaml
---
title: Arreglar el doble salto en el prototipo
tags: [godot, bug]
status: active
pinned: false
---
```

| Campo | Qué es |
|---|---|
| `title` | Lo que se ve en la lista. Si falta, se usa el primer `# encabezado` y, si tampoco hay, el nombre del archivo. |
| `tags` | Lista plana. Minúsculas, una palabra, sin `#`. |
| `status` | `none`, `active`, `onHold`, `completed`, `dropped`. Es el flujo de trabajo, no una etiqueta. |
| `pinned` | `true` la fija arriba de la lista. |

**Estado y etiqueta no son lo mismo.** El estado dice en qué punto está el
trabajo; la etiqueta dice de qué trata. Una nota tiene un estado y las
etiquetas que haga falta.

## Herramientas

Usa el servidor MCP `notes`, no `grep` ni `cat` sobre el directorio: devuelve
los metadatos ya parseados y escribe el frontmatter correcto.

| Para | Herramienta |
|---|---|
| Buscar | `list_notes(query)` |
| Leer una nota entera | `read_note(path)` |
| Crear | `create_note(title, notebook, tags, body, status, template)` |
| Editar o cambiar estado/etiquetas | `update_note(path, ...)` |
| Borrar | `trash_note(path)` — mueve a `.trash/`, no borra |
| Explorar | `list_tags()`, `list_notebooks()`, `list_templates()` |

### El lenguaje de búsqueda

`list_notes` acepta cualificadores, combinables, con `-` para excluir:

```
tag:godot status:active            notas activas etiquetadas godot
book:godot/ui                      el notebook y sus subnotebooks
"doble salto" -tag:archivo         frase en título o cuerpo, excluyendo una etiqueta
title:"Sprint 10" pinned:true
```

Un término sin cualificador busca en el título y en el cuerpo.

## Cómo escribir el cuerpo

- **Empieza por lo concreto.** La primera línea debe decir qué pasó o qué se
  decidió, no presentar el tema.
- **Encabezados `##` solo cuando hay varias secciones de verdad.** Una nota de
  cinco líneas no necesita estructura.
- **Bloques de código con su lenguaje**, y cuando vengan de un archivo del
  proyecto, con la ruta y la línea en el texto que los precede, para poder
  volver.
- **Enlaces entre notas** con markdown normal y ruta relativa al vault:
  `[Modelo de datos](godot/modelo-de-datos.md)`. Nada de `[[wikilinks]]`: ni el
  panel ni el MCP los resuelven.
- **Las listas de tareas** como `- [ ]` / `- [x]`.

## Reglas

- **No inventes contenido.** Si el usuario pide rellenar una nota y no hay
  información suficiente, pregunta o deja la sección vacía. Una nota con datos
  inventados es peor que una vacía.
- **Edita en sitio.** Si una nota ya existe para el tema, actualízala en vez de
  crear una segunda; búscala antes con `list_notes`.
- **No borres.** `trash_note` mueve a la papelera; el usuario vacía cuando
  quiera.
- **No toques `~/notes`.** Es otro directorio, con material de trabajo, y está
  fuera de los límites. El vault de estas notas es `~/notes-ui`.
- Si una nota pasa de ~300 líneas, propón partirla (hay una skill
  `split-long-note` para el caso).
