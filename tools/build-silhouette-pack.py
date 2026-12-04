"""
Assemble the traced SVGs into a DebbieV2 avatar pack.

Naming matters twice over:
  * the picker shows the file name, so it is the avatar's id;
  * assets/avatars already holds 96 avatars from the other packs, including
    dragon, fairy, ghost, phoenix, unicorn and mermaid. Shipping those names
    again would silently overwrite the existing drawings on install, so every
    file here is prefixed `sil-` and the set can sit beside the others.
"""
import json, os, re, sys

# usage: build-silhouette-pack.py <traced-svg-dir> [pack-dir]
#   traced-svg-dir  the folder trace-silhouettes.py wrote (v01.svg ...)
#   pack-dir        defaults to ../avatars-silhouettes beside this script
HERE = os.path.dirname(os.path.abspath(__file__))
SRC = sys.argv[1] if len(sys.argv) > 1 else r'C:\v\traced'
PACK = sys.argv[2] if len(sys.argv) > 2 else os.path.join(HERE, '..', 'avatars-silhouettes')
SKIP = {'v18'}          # a sheet of five figures: unreadable at 96 px

NAMES = {
    'v01': 'knight',        'v02': 'archer',        'v03': 'wizard',
    'v04': 'orc',           'v05': 'dragon',        'v06': 'cleric',
    'v07': 'zombie',        'v08': 'skeleton',      'v09': 'necromancer',
    'v10': 'wraith',        'v11': 'monster',       'v12': 'ghost',
    'v13': 'demon',         'v14': 'angel',         'v15': 'phoenix',
    'v16': 'unicorn',       'v17': 'phoenix-flame', 'v19': 'phoenix-risen',
    'v20': 'mermaid',       'v21': 'golem',         'v22': 'elemental',
    'v23': 'fairy',         'v24': 'fairy-rising',  'v25': 'fairy-dust',
    'v26': 'fairy-moon',    'v27': 'sorceress',     'v28': 'sorceress-staff',
    'v29': 'enchantress',   'v30': 'warrior',       'v31': 'elf',
    'v32': 'marionette',    'v33': 'woman',         'v34': 'robot',
    'v35': 'astronaut',     'v36': 'rocket',        'v37': 'shuttle',
    'v38': 'jet',           'v39': 'jet-fighter',   'v40': 'warship',
    'v41': 'cruiser',
}


def title(name):
    return ' '.join(w.capitalize() for w in name.split('-'))


def main():
    av = os.path.join(PACK, 'avatars')
    os.makedirs(av, exist_ok=True)

    made = []
    for vid, name in NAMES.items():
        src = os.path.join(SRC, vid + '.svg')
        if not os.path.exists(src):
            print('missing', src)
            continue
        svg = open(src, encoding='utf-8').read()
        # the traced title is the working id (v07); the shipped one is the avatar
        svg = re.sub(r'<title>[^<]*</title>', f'<title>{title(name)}</title>', svg)
        svg = svg.replace('aria-label="silhouette"', f'aria-label="{title(name)}"')
        # currentColor is wrong here: an SVG opened through <img> inherits nothing
        # from the page, so it resolves to black and vanishes on these dark tiles.
        svg = svg.replace('fill="currentColor"', 'fill="#dfe7f7"')
        out = os.path.join(av, f'sil-{name}.svg')
        with open(out, 'w', encoding='utf-8', newline='\n') as fh:
            fh.write(svg)
        made.append(name)

    manifest = {
        'name': 'avatars-silhouettes',
        'label': 'Silhouette Avatars',
        'description': (
            'Forty black silhouettes drawn as vector art: knight, archer, elf, '
            'wizard, sorceress, cleric, warrior, rogue, fairy, phoenix, dragon, '
            'demon, angel, golem, mermaid, unicorn, undead, and a run of ships and '
            'rockets. Installing copies the set into assets\\avatars\\ so they '
            'appear in the avatar picker beside the other packs.'
        ),
        'version': '1.0',
        'author': 'magicalmutation-coder',
        'category': 'Avatars',
        'enabledByDefault': True,
        'pane': True,
        'routes': False,
        'tabGroup': 'apps',
        'icon': '',
        'symbol': 'camera',
        'avatars': True,
    }
    # icon is left empty on purpose: the dashboard falls back to `symbol`, and an
    # emoji here is the one thing that has arrived mangled in every other pack.
    with open(os.path.join(PACK, 'module.json'), 'w', encoding='utf-8', newline='\n') as fh:
        json.dump(manifest, fh, indent=2)
        fh.write('\n')

    cards = '\n'.join(
        f'<div class="card"><img src="/assets/avatars/sil-{n}.svg" alt="{title(n)}">'
        f'<span class="nm">{title(n)}</span><span class="hint">sil-{n}</span></div>'
        for n in made
    )
    html = f'''<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Silhouette Avatars - DebbieV2</title>
<link rel="stylesheet" href="/assets/theme.css">
<script src="/assets/embed.js"></script>
<style>
  :root{{--panel:#0c121b}}
  *{{box-sizing:border-box}}
  html,body{{margin:0;min-height:100%;background:var(--bg);color:var(--txt);font:13px/1.5 var(--sans)}}
  body{{padding:16px}}
  h1{{font:600 12px var(--mono);letter-spacing:.14em;text-transform:uppercase;color:var(--dim);margin:0 0 6px}}
  p{{color:var(--dim2);font-size:12px;margin:0 0 16px}}
  .grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(112px,1fr));gap:10px}}
  .card{{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:8px;display:flex;flex-direction:column;align-items:center;gap:3px}}
  .card img{{width:80px;height:80px;display:block}}
  .nm{{font-weight:600;font-size:12px;text-align:center}}
  .hint{{font-size:9.5px;color:var(--dim2)}}
</style>
</head>
<body>
<h1>Silhouette Avatars</h1>
<p>{len(made)} black silhouettes, traced to vector. Choose any in Settings &gt; Crew &gt; avatar, or on a bot's right-click picker.</p>
<div class="grid">
{cards}
</div>
</body>
</html>
'''
    with open(os.path.join(PACK, 'avatars-silhouettes.html'), 'w', encoding='utf-8', newline='\n') as fh:
        fh.write(html)

    print('wrote', len(made), 'avatars')
    print('skipped:', ', '.join(sorted(SKIP)))


if __name__ == '__main__':
    main()
