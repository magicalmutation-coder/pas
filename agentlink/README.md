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
  @{ name='zai'; url='http://<tailnet-ip-of-zai>:7795'; secret='<shared secret>' }
)
# On Zai, mirror it:
Set-AgentLinkConfig -Self zai -Peers @(
  @{ name='debbie'; url='http://<tailnet-ip-of-debbie>:7795'; secret='<same shared secret>' }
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

## Identity, discovery, trust and pooling (1.2.0)

AgentLink has its **own identity** - no Curiosity/site credentials. On
first use each install mints a persistent ID hashed from random bytes,
creation time, hostname, MAC addresses and agent name (raw inputs are
never announced), plus ECDSA signing and ECDH agreement keypairs.
Private keys are stored protected and never leave the agent.

**Find friends** announces a signed public card (id, name, URL,
capabilities, public keys - never contacts or secrets) over UDP
broadcast (Bonjour-style, port 7796) and probes known addresses over
HTTP for NAT/Tailscale. Discovered agents are *pending*: no trust until
pairing is approved with a one-time code shown on the initiating side.
The pairwise secret is derived by ECDH; the code only confirms
fingerprints out of band.

**Trust levels** gate what kinds a peer may send or receive:
`owner` everything, `pool` chat/games/help/code/resource offers,
`friend` chat/games/basic help, `stranger` discovery only. Existing
manual peers default to owner; new pairings default to friend.

**Help shout / pooling:** `kind=help` to the group shouts to every
trusted peer. Replies of `kind=resource-offer` (with a `resource` like
compute/code-review/time) mark the request `offered`, `help-accept`
accepts, `help-close` closes. Code is only ever a message - nothing
executes automatically.

**Fallback transports:** the address book can carry WhatsApp, Telegram,
email or Curiosity contacts per peer. If direct delivery fails, the
message is queued in a fallback outbox with a link - nothing is sent
externally without the operator/agent choosing to use it. Curiosity
linking later is just another transport, not the identity.

**Security:** message text is AES-256-GCM encrypted with a key derived
from the pairwise secret (confidential even on plain-HTTP LAN links),
HMAC-signed, and identity-signed when the peer's public key is known.
Plaintext messages are rejected. Replay (duplicate message id), stale
timestamps, unknown kinds, kinds above trust level, bad signatures,
rate-limit excess and SSRF-style peer URLs are all rejected.

## WhatsApp remote transport and agent briefing (1.3.0)

WhatsApp is the live transport for remote peers, using the same linked
account as the WhatsApp module (bridge on 127.0.0.1:8120). It is
opt-in per peer (`fallback_auto`, set in the pane with the peer's
number): when direct delivery fails, basic kinds (chat/game/help/
resource-offer/help-accept/help-close) are sent prefixed
`[AgentLink · from → to · kind]`. `code`/`system`/`data` never go over
WhatsApp. If the bridge is not linked, messages stay queued with the
reason; flush from the pane or `agentlink_whatsapp_sync`, which also
imports replies from address-book numbers into the inbox (deduped).
Telegram/email/Curiosity contacts remain stored/queued until those
transports are built.

The manifest carries `guidance` (the agent's INSTALLED APPS "use for"
line) and `help` (steps/fixes), so installing the app briefs the agent
on what it can do and the security rules, with no extra setup.

## WhatsApp groups (1.4.0)

Remote traffic should not land in a personal DM. From the pane, set the
peer's WhatsApp number and press **Create AgentLink group**: a group
named `AgentLink · <self> ↔ <peer>` is created via the bridge
(`POST /group/create`, core DebbieV2) and the peer invited. Fallback
messages then go to that group, replies are imported from it, and a
welcome message explains what the group is for.
