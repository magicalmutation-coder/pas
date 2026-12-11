/* assets\mutants.js
 *
 * Draws the mutants: pure inline SVG in the same shapes as curiositycomputing.co.uk
 * (includes\mutants.php), so nothing here depends on an image file. Each tube is
 * built from three small decisions — a palette, a face and an accessory — which
 * is why 26 of them fit in a table rather than in 26 drawings.
 *
 * Two jobs:
 *   1. window.MM, so the theme editor can show a real row of tubes instead of a
 *      screenshot that goes stale.
 *   2. on the dashboard, ask which theme is active and, if it asks for them,
 *      hang test-tube rails down both edges and lay the CRT lines over the page.
 *
 * Nothing happens unless a theme asks for it. The default theme loads this file
 * and gets no extra DOM at all.
 */
(function () {
  'use strict';

  if (window.MM) return;

  // ---- the pieces ---------------------------------------------------------
  // [body colour, belly shadow]
  var PALETTES = {
    green:  ['#00FF66', '#0a3d1e'],
    amber:  ['#FFB000', '#4d3400'],
    cyan:   ['#66FFFF', '#0a3d3d'],
    pink:   ['#FF7AD9', '#4d0a33'],
    violet: ['#B78CFF', '#2a0a4d'],
    lime:   ['#9DFF00', '#2a4d00'],
    orange: ['#FF9F1C', '#4d2a00'],
    berry:  ['#FF5C8A', '#4d0a20'],
    mint:   ['#7CFFB2', '#0a4d2a'],
    sky:    ['#5CB8FF', '#0a2a4d']
  };

  // variant -> [palette, face, accessory, behaviour]
  var VARIANTS = {
    blob:       ['green',  'happy',     'none',       'bounce-low'],
    amber:      ['amber',  'happy',     'none',       'bounce-low'],
    cyan:       ['cyan',   'happy',     'none',       'bounce-low'],
    pink:       ['pink',   'happy',     'none',       'bounce-low'],
    historian:  ['green',  'happy',     'glasses',    'wobble'],
    messenger:  ['cyan',   'happy',     'envelope',   'bounce-low'],
    floppy:     ['amber',  'happy',     'floppy',     'wobble'],
    spanner:    ['green',  'happy',     'spanner',    'bounce-low'],
    stirrer:    ['violet', 'happy',     'stir',       'wobble'],
    sleeper:    ['pink',   'sleepy',    'zzz',        'float'],
    peeker:     ['green',  'happy',     'none',       'peek'],
    bouncer:    ['lime',   'happy',     'none',       'bounce-high'],
    boing:      ['orange', 'surprised', 'none',       'bounce-wild'],
    violet:     ['violet', 'happy',     'none',       'wobble'],
    mint:       ['mint',   'wink',      'none',       'bounce-low'],
    berry:      ['berry',  'surprised', 'none',       'bounce-high'],
    sky:        ['sky',    'wink',      'goggles',    'bounce-low'],
    spotty:     ['orange', 'happy',     'spots',      'bounce-low'],
    stripey:    ['violet', 'happy',     'stripes',    'wobble'],
    dizzy:      ['cyan',   'dizzy',     'none',       'spin'],
    wizard:     ['violet', 'happy',     'wizard-hat', 'wobble'],
    bow:        ['pink',   'happy',     'bow',        'bounce-high'],
    goggles:    ['lime',   'happy',     'goggles',    'bounce-low'],
    antenna:    ['amber',  'surprised', 'antenna',    'bounce-wild'],
    crown:      ['berry',  'grumpy',    'crown',      'bounce-low'],
    headphones: ['green',  'happy',     'headphones', 'wobble']
  };

  var POOL = [
    ['blob',       'Bubbles',        'chief bubbler'],
    ['bouncer',    'Boing',          'bounces. A lot.'],
    ['boing',      'Sprocket',       'boings at random'],
    ['amber',      'Professor Fuzz', 'invented the wobble'],
    ['cyan',       'Pip',            'waves at everyone'],
    ['stirrer',    'Madame Swirl',   'stirs the potions'],
    ['pink',       'Poppy',          'pink and proud'],
    ['violet',     'Vex',            'slightly purple'],
    ['mint',       'Minto',          'minty fresh mutant'],
    ['berry',      'Berry',          'surprised, always'],
    ['sky',        'Skye',           'wears goggles. Why?'],
    ['spotty',     'Dotty',          'covered in spots'],
    ['stripey',    'Ziggy',          'stripes for days'],
    ['dizzy',      'Wobbles',        'permanently dizzy'],
    ['wizard',     'Merlin Jr',      'tiny wizard, big hat'],
    ['bow',        'Bows',           'dressed up, nowhere to go'],
    ['goggles',    'Goggles',        'sees everything'],
    ['antenna',    'Antenna',        'picks up strange signals'],
    ['crown',      'King Grump',     'grumpy. Royal, though.'],
    ['headphones', 'DJ Fuzz',        'always listening'],
    ['sleeper',    'Snoozer',        'asleep on the job'],
    ['messenger',  'Postman Pip',    'delivers your message'],
    ['floppy',     'Floppy',         'carries the files. Slowly.'],
    ['spanner',    'Spanner',        'fixes things. Mostly.'],
    ['lime',       'Limey',          'zesty little mutant'],
    ['orange',     'Tango',          'orange you glad?']
  ];

  var SAYINGS = [
    'Mutation is encouraged.',
    'I have been in this tube since Tuesday.',
    'Do not lick the green one.',
    'The gauge says 47%. It is lying.',
    'I am technically a feature.',
    'Someone left the lid off again.',
    'We are all just code with eyebrows.',
    'Blorp.',
    'I filed a complaint. It mutated.',
    'Have you tried turning it off and on?',
    'Reality is on the blink. Normal service.',
    'I can smell your stack trace.'
  ];

  function esc(s) {
    return String(s == null ? '' : s).replace(/[&<>"']/g, function (c) {
      return { '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c];
    });
  }

  function rnd(n) { return Math.floor(Math.random() * n); }
  function pick(a) { return a[rnd(a.length)]; }

  var uid = 0;

  // ---- faces --------------------------------------------------------------
  function faceOf(face) {
    if (face === 'sleepy') {
      return {
        eyes: '<g stroke="#000" stroke-width="2" stroke-linecap="round"><path d="M-13,-5 h9"/><path d="M4,-5 h9"/></g>',
        mouth: '<path d="M-4,7 q4,3 8,0" stroke="#000" stroke-width="2" fill="none" stroke-linecap="round"/>'
      };
    }
    if (face === 'surprised') {
      return {
        eyes: '<g class="mm-eyes"><circle cx="-8" cy="-4" r="6" fill="#fff"/><circle cx="8" cy="-4" r="6" fill="#fff"/><circle cx="-8" cy="-4" r="3" fill="#000"/><circle cx="8" cy="-4" r="3" fill="#000"/></g>',
        mouth: '<circle cx="0" cy="8" r="3.5" fill="#000"/>'
      };
    }
    if (face === 'grumpy') {
      return {
        eyes: '<g><circle cx="-8" cy="-4" r="5" fill="#fff"/><circle cx="8" cy="-4" r="5" fill="#fff"/><circle cx="-7" cy="-3" r="2.4" fill="#000"/><circle cx="9" cy="-3" r="2.4" fill="#000"/><path d="M-14,-12 L-3,-9 M14,-12 L3,-9" stroke="#000" stroke-width="2" stroke-linecap="round"/></g>',
        mouth: '<path d="M-5,8 h10" stroke="#000" stroke-width="2" stroke-linecap="round"/>'
      };
    }
    if (face === 'dizzy') {
      return {
        eyes: '<g stroke="#000" stroke-width="2" stroke-linecap="round"><path d="M-13,-9 L-3,1 M-3,-9 L-13,1"/><path d="M3,-9 L13,1 M13,-9 L3,1"/></g>',
        mouth: '<path d="M-5,7 q2.5,-3 5,0 q2.5,3 5,0" stroke="#000" stroke-width="2" fill="none" stroke-linecap="round"/>'
      };
    }
    if (face === 'wink') {
      return {
        eyes: '<g><circle cx="-8" cy="-4" r="5" fill="#fff"/><circle cx="-7" cy="-3" r="2.4" fill="#000"/><path d="M3,-5 q5,4 10,0" stroke="#000" stroke-width="2" fill="none" stroke-linecap="round"/></g>',
        mouth: '<path d="M-5,6 q5,5 10,0" stroke="#000" stroke-width="2" fill="none" stroke-linecap="round"/>'
      };
    }
    return {
      eyes: '<g class="mm-eyes"><circle cx="-8" cy="-4" r="5" fill="#fff"/><circle cx="8" cy="-4" r="5" fill="#fff"/><circle cx="-7" cy="-3" r="2.4" fill="#000"/><circle cx="9" cy="-3" r="2.4" fill="#000"/></g>',
      mouth: '<path d="M-5,6 q5,5 10,0" stroke="#000" stroke-width="2" fill="none" stroke-linecap="round"/>'
    };
  }

  function accessoryOf(acc, dark) {
    switch (acc) {
      case 'glasses':
        return '<g stroke="#000" stroke-width="1.6" fill="none"><circle cx="-8" cy="-4" r="7"/><circle cx="8" cy="-4" r="7"/><path d="M-1,-4 h2"/></g>' +
               '<g transform="translate(14,12) rotate(-12)"><rect x="0" y="0" width="16" height="11" rx="1.5" fill="#fff" stroke="#000"/><path d="M8,0 v11" stroke="#000"/></g>';
      case 'envelope':
        return '<g transform="translate(-26,10)"><rect x="0" y="0" width="18" height="12" rx="1.5" fill="#fff" stroke="#000"/><path d="M0,0 L9,7 L18,0" fill="none" stroke="#000"/></g>';
      case 'floppy':
        return '<g transform="translate(12,8) rotate(10)"><rect x="0" y="0" width="16" height="16" rx="2" fill="#111" stroke="#fff"/><rect x="4" y="2" width="8" height="6" fill="#fff"/><rect x="4" y="10" width="8" height="4" fill="#fff"/></g>';
      case 'spanner':
        return '<g transform="translate(16,-14) rotate(35)" stroke="#ddd" stroke-width="3" fill="none" stroke-linecap="round"><path d="M0,0 L14,0"/><circle cx="18" cy="0" r="4" fill="none"/></g>';
      case 'stir':
        return '<g class="mm-stir-stick"><path d="M14,-26 L24,6" stroke="#ddd" stroke-width="3" stroke-linecap="round"/><ellipse cx="25" cy="10" rx="4" ry="6" fill="#ddd"/></g>';
      case 'zzz':
        return '<g class="mm-zzz" fill="#FF7AD9" font-family="monospace" font-size="13" font-weight="bold"><text x="16" y="-24">Z</text></g>' +
               '<g class="mm-zzz" style="animation-delay:1s" fill="#FF7AD9" font-family="monospace" font-size="11" font-weight="bold"><text x="24" y="-30">z</text></g>';
      case 'bow':
        return '<g transform="translate(0,-26)" fill="#FF5C8A"><path d="M0,0 L-12,-7 L-12,7 Z"/><path d="M0,0 L12,-7 L12,7 Z"/><circle r="3" fill="#FF9EBB"/></g>';
      case 'wizard-hat':
        return '<g transform="translate(0,-24)"><path d="M-16,0 L0,-22 L16,0 Z" fill="#5B2D8E" stroke="#B78CFF" stroke-width="1.5"/><ellipse cx="0" cy="0" rx="20" ry="4" fill="#5B2D8E" stroke="#B78CFF" stroke-width="1.5"/><circle cx="2" cy="-16" r="2" fill="#FFD700"/><circle cx="-6" cy="-8" r="1.6" fill="#FFD700"/></g>';
      case 'goggles':
        return '<g stroke="#111" stroke-width="2" fill="rgba(255,255,255,0.35)"><circle cx="-8" cy="-4" r="7.5"/><circle cx="8" cy="-4" r="7.5"/><path d="M-1,-4 h2"/></g>';
      case 'antenna':
        return '<g><path d="M0,-22 L0,-34" stroke="#000" stroke-width="2" stroke-linecap="round"/><circle class="mm-antenna-ball" cx="0" cy="-37" r="3.5" fill="#FF9F1C"/></g>';
      case 'spots':
        return '<g fill="' + dark + '" opacity="0.7"><circle cx="-14" cy="8" r="3"/><circle cx="15" cy="-12" r="2.5"/><circle cx="10" cy="12" r="2"/></g>';
      case 'stripes':
        return '<g stroke="' + dark + '" stroke-width="3" stroke-linecap="round" opacity="0.8"><path d="M-18,-14 L-8,-18"/><path d="M-16,0 L-6,-4"/><path d="M8,-18 L18,-14"/></g>';
      case 'crown':
        return '<g transform="translate(0,-24)" fill="#FFD700" stroke="#B8860B" stroke-width="1"><path d="M-12,0 L-12,-8 L-6,-3 L0,-10 L6,-3 L12,-8 L12,0 Z"/></g>';
      case 'headphones':
        return '<g stroke="#111" stroke-width="3" fill="none"><path d="M-18,-2 a18,18 0 0 1 36,0"/><rect x="-22" y="-4" width="7" height="12" rx="2" fill="#111"/><rect x="15" y="-4" width="7" height="12" rx="2" fill="#111"/></g>';
      default:
        return '';
    }
  }

  var BEHAVIOUR = {
    'bounce-low': 'mm-bob',
    'bounce-high': 'mm-bounce-high',
    'bounce-wild': 'mm-bounce-wild',
    wobble: 'mm-wobble',
    spin: 'mm-spin-slow',
    peek: 'mm-peek',
    float: 'mm-floaty'
  };

  // ---- one tube -----------------------------------------------------------
  function tube(variant, name, note, opts) {
    opts = opts || {};
    uid += 1;
    var clip = 'mmclip' + uid;

    var v = VARIANTS[variant] || VARIANTS.blob;
    var paletteKey = opts.color || v[0];
    var c = PALETTES[paletteKey] || (/^#[0-9a-fA-F]{6}$/.test(paletteKey) ? [paletteKey, '#111111'] : PALETTES.green);
    var body = c[0], dark = c[1];

    var face = opts.face || v[1];
    var accessory = (opts.accessory === undefined) ? v[2] : opts.accessory;
    var behaviour = opts.behaviour || v[3];
    var size = opts.size || 'normal';
    var caption = (opts.caption === undefined) ? true : !!opts.caption;
    var interactive = (opts.interactive === undefined) ? true : !!opts.interactive;

    var f = faceOf(face);
    // Randomised timing, so no two visits bounce in step.
    var delay = (opts.delay === undefined) ? (rnd(120) / 100) : Number(opts.delay);
    var dur = (opts.duration === undefined) ? ((220 + rnd(160)) / 100) : Number(opts.duration);
    var bobClass = BEHAVIOUR[behaviour] || 'mm-bob';

    var arm = (face === 'sleepy')
      ? '<path d="M-20,6 q-8,4 -4,10" stroke="#000" stroke-width="2.5" fill="none" stroke-linecap="round"/>'
      : '<path class="mm-wave-arm" d="M20,2 q10,-8 12,-16" stroke="#000" stroke-width="2.5" fill="none" stroke-linecap="round"/>';

    var sizeClass = size === 'small' ? ' mm-tube-sm' : (size === 'large' ? ' mm-tube-lg' : '');
    var style = ' style="--mm-delay:' + delay + 's;--mm-dur:' + dur + 's"';
    var tag = interactive ? 'figure' : 'div';
    var attrs = interactive
      ? ' tabindex="0" role="button" aria-label="' + esc(name + ' the mutant - click me') + '"'
      : ' aria-hidden="true"';

    var html = '<' + tag + " class=\"mm-tube" + sizeClass + "\" data-mutant=\"" + esc(name) + '"' + attrs + style + '>' +
      '<svg viewBox="0 0 120 170" width="104" height="147" aria-hidden="true">' +
        '<defs><clipPath id="' + clip + '"><rect x="38" y="16" width="44" height="132" rx="20"/></clipPath></defs>' +
        '<g clip-path="url(#' + clip + ')">' +
          '<rect x="38" y="72" width="44" height="76" fill="' + body + '" opacity="0.32"/>' +
          '<ellipse cx="60" cy="72" rx="22" ry="6" fill="' + body + '" opacity="0.45"/>' +
          '<circle class="mm-bubble" cx="50" cy="132" r="3" fill="#fff" opacity="0.7"/>' +
          '<circle class="mm-bubble" style="animation-delay:.9s" cx="62" cy="124" r="2.2" fill="#fff" opacity="0.7"/>' +
          '<circle class="mm-bubble" style="animation-delay:1.7s" cx="70" cy="136" r="2.6" fill="#fff" opacity="0.7"/>' +
          '<g class="' + bobClass + '" style="animation-delay:var(--mm-delay);animation-duration:var(--mm-dur)" transform="translate(60,108)">' +
            '<g fill="' + body + '">' +
              '<circle cx="-18" cy="-8" r="4.5"/><circle cx="18" cy="-8" r="4.5"/>' +
              '<circle cx="-12" cy="-18" r="4"/><circle cx="12" cy="-18" r="4"/><circle cx="0" cy="-22" r="4.5"/>' +
            '</g>' +
            '<circle r="22" fill="' + body + '"/>' +
            '<ellipse cx="0" cy="10" rx="12" ry="8" fill="' + dark + '" opacity="0.55"/>' +
            f.eyes + f.mouth +
            '<circle cx="-13" cy="3" r="2.5" fill="#FF9EBB" opacity="0.8"/><circle cx="13" cy="3" r="2.5" fill="#FF9EBB" opacity="0.8"/>' +
            arm + accessoryOf(accessory, dark) +
          '</g>' +
        '</g>' +
        '<rect x="38" y="16" width="44" height="132" rx="20" fill="rgba(0,255,102,0.05)" stroke="' + body + '" stroke-width="2.5"/>' +
        '<ellipse cx="60" cy="16" rx="22" ry="6" fill="none" stroke="' + body + '" stroke-width="2.5"/>' +
        '<rect x="30" y="148" width="60" height="8" rx="3" fill="none" stroke="' + body + '" stroke-width="2"/>' +
      '</svg>' +
      '<span class="mm-fizz" aria-hidden="true"></span>';

    if (caption) {
      html += '<figcaption><strong>' + esc(name) + '</strong><span>' + esc(note) + '</span></figcaption>';
    }
    if (interactive) {
      html += '<div class="mm-speech" aria-live="polite"></div>';
    }
    return html + '</' + tag + '>';
  }

  // ---- randomness ---------------------------------------------------------
  function randomMutants(n, exclude) {
    exclude = exclude || [];
    var pool = POOL.filter(function (m) { return exclude.indexOf(m[1]) < 0; });
    for (var i = pool.length - 1; i > 0; i--) {
      var j = rnd(i + 1), t = pool[i]; pool[i] = pool[j]; pool[j] = t;
    }
    return pool.slice(0, Math.max(1, n));
  }

  function row(mutants, opts) {
    var out = '<div class="mm-tube-row" role="group" aria-label="The mutant lab">';
    mutants.forEach(function (m) {
      out += tube(m[0] || 'blob', m[1] || 'Bubbles', m[2] || '', m[3] || opts || {});
    });
    return out + '</div>';
  }

  function rowRandom(n, opts) { return row(randomMutants(n), opts); }

  function peekHtml() {
    return '<span class="mm-peeker" title="A mutant is watching you. Friendly, probably.">' +
      '<svg viewBox="0 0 40 40" aria-hidden="true"><g class="mm-peek">' +
      '<circle cx="20" cy="24" r="13" fill="#00FF66"/>' +
      '<circle cx="8" cy="14" r="3" fill="#00FF66"/><circle cx="32" cy="14" r="3" fill="#00FF66"/>' +
      '<g class="mm-eyes"><circle cx="15" cy="22" r="3.4" fill="#fff"/><circle cx="25" cy="22" r="3.4" fill="#fff"/>' +
      '<circle cx="16" cy="23" r="1.7" fill="#000"/><circle cx="26" cy="23" r="1.7" fill="#000"/></g>' +
      '<path d="M16,29 q4,3 8,0" stroke="#000" stroke-width="1.6" fill="none" stroke-linecap="round"/>' +
      '</g></svg></span>';
  }

  // ---- behaviour ----------------------------------------------------------
  // Fizz: a bubble now and then out of a random tube. Capped by construction -
  // each bubble removes itself when its animation ends.
  function startFizz(root) {
    if (!root || !root.querySelectorAll) return;
    // One interval per container. The picker re-renders its preview on every
    // card click, and a fresh interval each time would leak a timer per click.
    if (root.dataset && root.dataset.mmFizz === '1') return;
    if (root.dataset) root.dataset.mmFizz = '1';
    if (window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
    setInterval(function () {
      var tubes = root.querySelectorAll('.mm-tube');
      if (!tubes.length) return;
      var tubeEl = tubes[rnd(tubes.length)];
      var fizz = tubeEl.querySelector('.mm-fizz');
      if (!fizz) return;
      if (fizz.childElementCount > 3) return;
      var b = document.createElement('span');
      b.className = 'mm-fizz-bubble';
      var size = 3 + rnd(4);
      b.style.width = size + 'px';
      b.style.height = size + 'px';
      b.style.left = (10 + rnd(60)) + '%';
      b.style.animationDuration = (1.8 + Math.random() * 1.4).toFixed(2) + 's';
      fizz.appendChild(b);
      setTimeout(function () { if (b.parentNode) b.parentNode.removeChild(b); }, 3400);
    }, 1400);
  }

  // Click a mutant and it says something. Delegated once for the whole document.
  function startSpeech() {
    document.addEventListener('click', function (ev) {
      var t = ev.target && ev.target.closest ? ev.target.closest('.mm-tube') : null;
      if (!t) return;
      var out = t.querySelector('.mm-speech');
      if (!out) return;
      out.textContent = pick(SAYINGS);
      t.classList.remove('mm-excited');
      // Force the animation to restart on a second click.
      void t.offsetWidth;
      t.classList.add('mm-excited');
      setTimeout(function () { t.classList.remove('mm-excited'); }, 700);
    });
    document.addEventListener('keydown', function (ev) {
      if (ev.key !== 'Enter' && ev.key !== ' ') return;
      var t = ev.target && ev.target.closest ? ev.target.closest('.mm-tube[role="button"], .mm-tube:focus') : null;
      if (!t) return;
      ev.preventDefault();
      var out = t.querySelector('.mm-speech');
      if (out) out.textContent = pick(SAYINGS);
    });
  }

  function buildRails(n) {
    var wrap = document.createElement('div');
    wrap.className = 'mm-side-rails';
    wrap.setAttribute('aria-hidden', 'true');
    ['mm-side-left', 'mm-side-right'].forEach(function (side) {
      var col = document.createElement('div');
      col.className = 'mm-side-rail ' + side;
      randomMutants(n).forEach(function (m) {
        col.insertAdjacentHTML('beforeend', tube(m[0], m[1], m[2], { size: 'small', caption: false, interactive: false }));
      });
      wrap.appendChild(col);
    });
    // A class on the body, so the stylesheet can give the page a gutter for them
    // without ui.html having to know that rails exist.
    document.body.classList.add('mm-rails');
    return wrap;
  }

  function buildCrt(soft) {
    var d = document.createElement('div');
    d.className = 'mm-crt' + (soft ? ' mm-crt-soft' : '');
    d.setAttribute('aria-hidden', 'true');
    return d;
  }

  window.MM = {
    palettes: PALETTES,
    variants: VARIANTS,
    pool: POOL,
    sayings: SAYINGS,
    tube: tube,
    row: row,
    rowRandom: rowRandom,
    randomMutants: randomMutants,
    peek: peekHtml,
    railing: buildRails,
    fizz: startFizz,
    speech: startSpeech,
    esc: esc
  };

  // ---- on the dashboard ---------------------------------------------------
  // Ask which theme is active; only a theme that says so gets extra DOM. A 404
  // (the public pages answer /api/* with 404 at Caddy) or any error is simply
  // "no theme extras", never a broken page.
  function init() {
    if (document.documentElement.dataset.mmThemeDone) return;
    document.documentElement.dataset.mmThemeDone = '1';
    startSpeech();
    fetch('/api/modules/theme/state', { cache: 'no-store', credentials: 'same-origin' })
      .then(function (r) { return r.ok ? r.json() : null; })
      .then(function (j) {
        if (!j || !j.ok || !j.active) return;
        var t = j.active;
        if (t.crt) {
          document.body.appendChild(buildCrt(t.crt === 'soft'));
        }
        if (t.mutants) {
          document.body.appendChild(buildRails(3));
          startFizz(document.body);
        }
      })
      .catch(function () { /* no theme extras; the page is fine */ });
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', init);
  } else {
    init();
  }
})();
