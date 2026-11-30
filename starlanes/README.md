# StarLanes (launcher)

This package adds the **StarLanes launcher** to PowerAgent: a page with the
game's status, the game embedded, and a `starlanes_status` tool.

It does **not** contain the game. StarLanes runs as its own Docker stack beside
the agent, because a game restarted or rebuilt should never touch the dashboard,
its saves or its engine.

## Install the game

1. Put this file at `games/starlanes.compose.yml` next to your agent checkout
   (the dashboard repo already has `games/docker-compose.yml`).
2. Start it:

   ```sh
   docker compose -f games/starlanes.compose.yml up -d
   ```

3. It listens on `http://<host>:3100`. The launcher's page assumes port 3100;
   change `GAME_PORT` in `starlanes.html` if you move it.

The AI captains need an LLM. The compose file points them at the host's Ollama
(`http://host.docker.internal:11434`, model `gemma4:e2b-it-qat`). Any Ollama with
that model works; change `STARLANES_LLM_URL` / `STARLANES_MODEL` otherwise.

## What the page does

- Probes the game from the server (`/api/modules/starlanes/status`).
- Embeds it in a pane, and offers "open in a tab" - the game's own pages use
  absolute links, so it must keep its own origin.
- Adds `starlanes_status` for the agent.
