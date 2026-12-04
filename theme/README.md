# Theme — the dashboard's look, as data

A store app. Installing it is the whole installation: the stylesheet, the mutants
and their drawings are all served from this folder, so nothing is written into the
dashboard's own `assets\` and no core setting is involved.

## What is in here

```
module.json    the manifest: Settings > Theme, routes on
theme.html     the picker - cards, a live preview, one button to save
theme.psm1     reads themes.json, emits CSS, serves the files, stores the choice
themes.json    the themes: midnight, lab, brass, amber
mutants.css    the test-tube styles and animations
mutants.js     builds each tube as inline SVG; hangs the rails and the CRT lines
```

## How it reaches the page

The dashboard keeps two links and nothing else:

```html
<link rel="stylesheet" href="/api/modules/theme/theme.css">   <!-- last in <head> -->
<script src="/api/modules/theme/mutants.js" defer></script>
```

`assets/theme.css`, which every feature page already links, `@import`s the first
one. Both are a 404 away from being no-ops, so **uninstalling this app puts the
dashboard back on its built-in look** — that is why it can live in the store rather
than in the image.

`theme.css` is linked last in the head on purpose: a stylesheet is render-blocking,
so the theme applies before first paint (no flash), and being later in the document
it wins on equal specificity, so it overrides the tokens and body background
without `!important`.

## State

The choice lives in `/data/theme.json`, not inside this folder: the store replaces
the folder on an update, so a file kept here would be lost by the update that fixed
it. An unknown or missing id means "the first theme", which is the one that changes
nothing — deleting a theme in use cannot leave the dashboard broken.

## Adding a theme

One object in `themes.json`:

```json
{
  "id": "cobalt",
  "label": "Cobalt",
  "description": "Cold blue on near-black.",
  "swatch": ["#04070f", "#5cb8ff", "#0a2a4d"],
  "vars": { "--bg": "#04070f", "--txt": "#d6e8ff", "--cyan": "#5cb8ff" },
  "body": "radial-gradient(1000px 560px at 50% -10%, rgba(92,184,255,.12), transparent 60%), #04070f",
  "css": "",
  "mutants": false,
  "crt": "soft"
}
```

Publishing that change is a version bump in `module.json` plus a new hash in the
store's `index.json` — see the store's own README.

## Two things worth knowing

- **`mutants.css` is not linked by the dashboard.** The theme stylesheet imports it
  when a theme sets `mutants` *or* `crt` (the scanline rules live in that file too).
  A tube without it is an unstyled SVG — 104 px wide, stacked in normal flow at the
  bottom of the page. The `<svg>` also carries explicit `width`/`height`, so even
  that failure stays small.
- **`Get-ThemeList` returns its array as one object** (`,$out`), so piping it into
  `ForEach-Object` hands the array to the script block and every field comes back as
  a list of one. Assign first, then loop.
