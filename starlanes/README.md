# StarLanes (launcher + telemetry)

This package adds the **StarLanes launcher** to PowerAgent: a page with the
game's status and live telemetry, the game embedded, and two tools -
`starlanes_status` and `starlanes_captain`.

It does **not** contain the game. StarLanes runs as its own Docker stack beside
the agent, because a game restarted or rebuilt should never touch the dashboard,
its saves or its engine.

## Install the game

1. Put `starlanes.compose.yml` at `games/starlanes.compose.yml` next to you
   agent checkout (the dashboard repo already has `games/docker-compose.yml`).
2. Start it:

   ```sh
   docker compose -f games/starlanes.compose.yml up -d
   ```

3. It listens on `http://<host>:3100`. The launcher's page assumes port 3100;
   change `GAME_PORT` in `starlanes.html` if you move it.

The AI captains need an LLM. The compose file points them at the host's Ollama
(`http://host.docker.internal:11434`, model `gemma4:e2b-it-qat`). Any Ollama with
that model works; change `STARLANES_LLM_URL` / `STARLANES_MODEL` otherwise.

## The game's owner is you

The game's admin account is the owner of the dashboard, not a second captain:

```ini
# games/.env
STARLANES_ADMIN_USER=owner          # the dashboard's primary use
STARLANES_ADMIN_PASS=<password>
STARLANES_ADMIN_SYNC=1             # apply the password on boot; 2FA survives
```

## Telemetry for the agent

The launcher logs in to the game server-side and reads the galaxy snapshot, so
the agent can answer "what is my ship doing" without a browser. Set the same
account in the dashboard's `.env`:

```ini
PA_STARLANES_URL=http://host.docker.internal:3100
PA_STARLANES_USER=owner
PA_STARLANES_PASS=<same password as STARLANES_ADMIN_PASS>
```

If they do not match, the game answers 401 and the tool says so; leave the
password empty and telemetry is simply off (the page still shows status).

What you get: ship, credits, energy, hold, position, wanted level, plus the
galaxy's captain count, charted sectors, patrols, raider packs, outposts and
circulating credits. Read-only - the tools never move your ship.

## What the page does

- Probes the game from the server (`/api/modules/starlanes/status`).
- Embeds it in a pane, and offers "open in a tab" - the game's own pages use
  absolute links, so it must keep its own origin.
- Shows the telemetry as pills (ship, credits, energy, sector, captains).
