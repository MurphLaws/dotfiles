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

## Acceso: solo ves las notas que te han entregado, una por una

**Por defecto no ves nada.** El vault entero es invisible: `list_notes` vuelve
vacío, `read_note` falla y ni las etiquetas ni los notebooks del resto salen en
`list_tags` o `list_notebooks`. No es un filtro que puedas desactivar.

Una nota llega hasta ti de una sola forma: Nicolás la abre en el panel de
Neovim, pulsa `y` y te pega la **referencia** que sale de ahí.

```
note:3f9a2c71
```

Esa referencia es el único identificador que las herramientas aceptan. Las
rutas no sirven: `read_note(ref="work/algo.md")` falla aunque el archivo
exista.

**Una referencia es para un solo agente.** La primera sesión que la usa se
queda con la nota, y a partir de ahí los demás clientes (Copilot, otra sesión
de Claude) reciben el mismo «no tienes acceso» que recibirías tú con una nota
ajena. Lo que Nicolás le entrega a Copilot no pasa por aquí, y al revés. Por
eso no hay nada que negociar cuando una nota no aparece.

Cuando una nota que esperabas no aparezca:

- **Pídele la referencia.** «No tengo esa nota; ábrela en el panel, pulsa `y`
  y pégame la referencia.»
- **No la busques por otro camino.** Nada de `grep`, `cat`, `find` ni Read
  sobre `~/notes-ui`. Saltarse el MCP es saltarse el permiso, y las
  herramientas de archivo no están ahí para eso.
- **No pruebes referencias.** Son aleatorias; adivinar ids es exactamente lo
  que el modelo impide, y queda registrado.
- **No deduzcas su contenido** a partir de nombres de archivo o rutas que
  hayas visto en otro sitio.

Las notas que creas tú quedan a tu nombre y `create_note` te devuelve su
referencia: guárdala, es con lo que la vuelves a abrir. Si Nicolás la recupera
con `x` en el panel, dejas de verla.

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
| `id` | El identificador estable de la nota, del que sale su referencia `note:<id>`. Lo pone el panel o `create_note`; no lo escribas ni lo cambies tú. |

**Estado y etiqueta no son lo mismo.** El estado dice en qué punto está el
trabajo; la etiqueta dice de qué trata. Una nota tiene un estado y las
etiquetas que haga falta.

## Herramientas

Usa el servidor MCP `notes`, no `grep` ni `cat` sobre el directorio: devuelve
los metadatos ya parseados y escribe el frontmatter correcto.

| Para | Herramienta |
|---|---|
| Buscar entre las notas que tienes | `list_notes(query)` |
| Leer una nota entera | `read_note(ref)` |
| Crear | `create_note(title, notebook, tags, body, status, template)` |
| Editar o cambiar estado/etiquetas | `update_note(ref, ...)` |
| Borrar | `trash_note(ref)` — mueve a `.trash/`, no borra |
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
- **No leas el vault con herramientas de archivo.** Todo pasa por el MCP; es
  lo que respeta el permiso nota a nota.
- Si una nota pasa de ~300 líneas, propón partirla (hay una skill
  `split-long-note` para el caso).
