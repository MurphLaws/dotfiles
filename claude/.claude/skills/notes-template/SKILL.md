---
name: notes-template
description: Rellena una nota de ~/notes-ui creada a partir de una plantilla, siguiendo la estructura de la plantilla y preguntando solo lo que de verdad hay que decidir. Úsala cuando el usuario diga "rellena esta nota", "/notes-template", o pase la referencia (note:xxxxxxxx) de una nota que está vacía salvo por los encabezados de su plantilla.
argument-hint: [referencia de la nota: note:3f9a2c71]
---

# Rellenar una nota desde su plantilla

El usuario crea una nota a partir de una plantilla, escribe dos líneas de
contexto y te pasa su referencia (`note:3f9a2c71`, que sale de pulsar `y` en el
panel). Tu trabajo es dejarla completa y correcta.

Si no te dio una referencia, pídesela: sin ella la nota no existe para ti, y
no hay otra forma de llegar a ella.

## Procedimiento

1. **Lee la nota** con `read_note(ref)`. Fíjate en qué secciones tienen contenido y
   cuáles son solo el encabezado de la plantilla.
2. **Lee la plantilla de la que salió** con `list_templates`. Empareja por los
   encabezados. La plantilla puede traer instrucciones o ejemplos dentro —
   síguelos, y bórralos del resultado.
3. **Reúne el contexto que falta antes de escribir.** Si la nota menciona un
   repositorio, un archivo o un error, ve a leerlo. La diferencia entre una
   nota útil y una inventada es si fuiste a mirar.
4. **Pregunta solo lo que cambia el resultado.** Una decisión de diseño, cuál
   de dos enfoques, qué alcance tiene el trabajo: eso se pregunta. El formato,
   el orden de las secciones o cómo redactar algo: eso lo decides tú.
5. **Escribe de vuelta** con `update_note(ref, ...)`. Rellena cada sección, conserva el
   contenido que el usuario ya había puesto y respeta los encabezados de la
   plantilla; no los renombres ni los reordenes.
6. **Para ahí.** Si la nota es un plan de implementación, no implementes nada:
   deja el plan escrito y espera el visto bueno.

## Qué no hacer

- **No inventes.** Si no hay información para una sección y no puedes ir a
  buscarla, déjala vacía y dilo al terminar. Un informe de bug con pasos de
  reproducción inventados es activamente dañino.
- **No rellenes de paja.** Una sección con una frase honesta vale más que tres
  párrafos de relleno. Si *Related Issues* no tiene nada, se queda vacía.
- **No cambies el estado ni las etiquetas** salvo que el usuario lo pida. Son
  suyos.

## Al terminar

Una o dos frases: qué secciones rellenaste, qué dejaste vacío y por qué, y
cualquier cosa que descubriste leyendo el código y que el usuario debería
saber. No repitas el contenido de la nota — lo tiene delante.
