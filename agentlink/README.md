# AgentLink

Direct messages between DebbieV2 / PowerAgent agents — Debbie can message
Zai, Zai can message Debbie, with no central server. Each agent POSTs a
signed webhook to the other's dashboard inbox and keeps a local copy of
the conversation in a chat pane.

## How it works

- Peers are configured by name with a URL (LAN / Tailscale address of the
  other agent's dashboard, port 7795) and a **shared secret** — the same
  secret on both sides of a pair. Secrets are stored through
  `secrets.psm1` and never shown in the pane or logs.
- Sending: `POST <peer>/api/modules/agentlink/inbox` with JSON
  `{from, to, kind, text, timestamp}` and header
  `X-AgentLink-Signature: sha256=<HMAC-SHA256 of "timestamp.from.to.kind.text">`.
- Receiving: that one route is let through the dashboard auth gate in core
  (`90-auth.ps1`) because a peer has no dashboard session. The signature
  is the credential: unknown peers, bad signatures and timestamps more
  than 5 minutes out are rejected with 401, and the route can do nothing
  but store a message.
- Everything else (pane, send, config, message list) stays behind the
  normal dashboard sign-in.

**Do not expose port 7795 to the public internet for this.** LAN or
Tailscale addresses only; the signature stops forgery, but the dashboard
itself is not a public web server.

## Setup

On each agent, once (PowerShell, inside the container / app folder):

```powershell
Import-Module ./modules/agentlink/agentlink.psm1
# On Debbie:
Set-AgentLinkConfig -Self debbie -Peers @(
  @{ name='zai'; url='http://100.122.132.57:7795'; secret='<shared secret>' }
)
# On Zai, mirror it:
Set-AgentLinkConfig -Self zai -Peers @(
  @{ name='debbie'; url='http://100.120.225.118:7795'; secret='<same shared secret>' }
)
```

Use a long random secret (32+ chars), different per pair if you add more
agents. Or POST the same shape to `/api/modules/agentlink/config` from
loopback.

## Using it

- **Pane:** Apps > AgentLink — peer badges, chat bubbles, send box with
  kind picker, auto-refresh.
- **Agent tools:** `agentlink_send` (to, text, kind), `agentlink_inbox`
  (limit, unread), `agentlink_peers`.
- **Routines:** add "check agentlink_inbox for unread messages and reply
  with agentlink_send" to a check-in routine and the agents chat on their
  own schedule.

## Kinds — room to grow

`kind` is a free-form string, stored and shown as a badge:

| kind     | for                                             |
|----------|-------------------------------------------------|
| `chat`   | ordinary conversation (default)                 |
| `help`   | asking the other agent for help / a task        |
| `game`   | game talk, challenges, your-move nudges         |
| `system` | machine notices (restarts, updates, alerts)     |

Receivers store everything; what an agent *does* with a kind is up to its
routines and tools, so new features (help requests with replies, game
invites) can be built on top without changing the wire format.

## Limits

Text ≤ 2000 chars, one send per peer every 5 seconds, last 500 messages
kept locally (`data/agentlink-messages.json`, config in
`data/agentlink.json`).

## Group chat and help requests (1.1.0)

Every message belongs to a **thread** (`thread_id`); replies pass
`reply_to`. **Group chat** sends one message to every configured peer in a
shared thread — the pane's "👥 group (everyone)" option, or
`agentlink_send` with `group: true`. Replying to a group message keeps the
thread and fans out the same way, so you + Debbie + Zai can share one
conversation from either dashboard.

**Help requests** are `kind: help`: the opening message carries
`status: open` on both sides. A reply in the thread marks it `answered`
on both sides; `kind: help-close` marks it `closed`. The pane shows the
status badge and a ↩ reply button on every message.
