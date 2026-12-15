# DebbieTerm (PAS app)

Get the **DebbieTerm Android app** — the remote terminal for DebbieV2 /
PowerAgent agents — from your own agent: current staged version, a QR code
for the phone, an APK download button, and the update-folder address the
phone app checks for new versions.

## How it fits together

```
update folder (yours: NAS / LAN / tailnet)      this app (on the agent)
  version.json  ──────────────────────────────▶  pane: version + QR code
  debbieterm-<version>.apk ───────────────────▶  Download APK (proxied,
                                                  Range-resumable)
        ▲
        │  phone checks here directly
   DebbieTerm on the phone (Setup > APP UPDATE)
```

The APK is **not** in this package and not in the store. It lives in an
update folder you control, staged by whoever builds DebbieTerm. This app is
the shopfront: it reads the folder's `version.json`, produces the QR code,
and proxies the download for a signed-in browser.

Why the phone updates from the folder rather than from the agent's own
routes: core puts `/api/modules/*` behind the dashboard session gate, and
the DebbieTerm updater deliberately sends no session cookie to its update
source. The folder is reachable on LAN/tailnet with no login (like Eve's
update folder); the agent page is where a human gets the code and the file.
If core ever grows a public-route allowlist for store apps, the phone could
point at the agent instead.

## Setup

1. Install from **Apps > App Store > DebbieTerm**.
2. Open the pane and paste the update-folder address, e.g.
   `http://nas.local:8798/debbieterm/`. Nothing is pre-filled — no operator
   defaults ship in the package. Plain http is accepted only for
   private/LAN/tailnet addresses (same guard as the phone app); https
   anywhere. `DEBBIETERM_UPSTREAM_URL` overrides the saved value.
3. Optionally set a separate phone-facing address for the QR code, if the
   phone reaches the folder by a different route than the agent does
   (Tailscale 100.x vs LAN 192.168.x, say).

Config is stored beside the other app configs (`/data/data/debbieterm.json`
in the container, `data\debbieterm.json` in a desktop install,
`DEBBIETERM_CONFIG_PATH` to override). It holds only the two addresses —
no secrets.

## Staging a release

Drop the signed APK into the update folder, then write `version.json`
beside it (write to a temp name and rename, so the phone never sees a
half-written manifest):

```json
{
  "version": "2.21.0",
  "versionCode": 20210,
  "file": "debbieterm-2.21.0.apk",
  "size": 12345678,
  "sha256": "<64 hex chars>",
  "notes": "What changed"
}
```

Every staged build must share the one signing key or Android refuses to
update in place. The phone verifies size + sha256 before offering the
install prompt, and never installs unverified.

Opening the folder address in a browser returns 404 — expected; it is not
a web page, it only serves `version.json` and the APK.

## Routes and tool

Under `/api/modules/debbieterm/` (dashboard session required):

| route | what |
|---|---|
| `GET state` | configured folder, phone address, staged manifest or honest error |
| `POST config` | `{upstream_url, phone_url}` — validated, saved |
| `GET download` | streams the staged APK from the folder, Range forwarded |
| `GET version.json` | the validated manifest |

Agent tool: `debbieterm_status` (read-only) — folder + staged version, or
that nothing is configured/staged yet.
