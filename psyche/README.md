# Psyche

The agent's inner life, as a pane and fifteen tools. Rescued from DebbieBot v1's
`belief-store`, `emotional-memory`, `curiosity-shelf`, `goal-engine`,
`initiative-engine`, `dream-engine` and `growth-loop`, which were JavaScript
wired into a chat bot; the machinery is the same, the storage is JSON and the
entry points are tools.

Nothing here calls a model. Dreams are assembled from words that are already in
the app, beliefs lose confidence as they go untouched, and the mood drifts back
to a baseline. That is the point: the pane shows thinking the operator can audit
rather than prose invented on the spot.

## What it keeps

Six files in the app's `data` folder (`modules/psyche/data`, on the volume):

| File | What it holds |
|---|---|
| `beliefs.json` | a claim, a confidence from 0 to 1, where it came from, how often it has been used, when it was last touched |
| `mood.json` | valence -1..1, arousal 0..1, a label and note, and the last 50 changes |
| `goals.json` | a goal with ordered steps, priority, status and an age |
| `curiosity.json` | open questions with a score |
| `dreams.json` | the last 60 cycles: fragments, theme, tension, insight |
| `journal.json` | free lines, each with the tag it was filed under |
| `growth.json` | a numeric snapshot taken on every tick and every dream |

Caps are enforced on write (150 beliefs, 60 goals, 120 questions, 60 dreams, 600
journal lines, 720 growth points), so a chatty agent cannot grow a file without
end.

## Tools

| Tool | Policy | What it does |
|---|---|---|
| `psyche_state` | allow | everything at once: counts, mood, open goals, top questions, recent dreams |
| `psyche_belief_add` | allow | record a claim with a confidence and a source |
| `psyche_belief_list` | allow | beliefs, strongest first, optionally only those matching a word |
| `psyche_belief_forget` | **ask** | delete a belief by id |
| `psyche_mood` | allow | read the mood, or nudge it (a delta, a label, a note) |
| `psyche_goal_add` | allow | add a goal with steps, priority |
| `psyche_goal_step` | allow | mark one step done (by index) and report the count |
| `psyche_goal_list` | allow | goals with their steps and status |
| `psyche_curiosity_add` | allow | file a question worth answering |
| `psyche_curiosity_pick` | allow | take the highest-scoring open question, marking it asked |
| `psyche_curiosity_answer` | allow | record the answer and close the question |
| `psyche_dream` | allow | run a dream pass now (the tick also runs one after eight idle hours) |
| `psyche_journal_add` | allow | add a line, tagged |
| `psyche_journal_recent` | allow | the last N lines, newest first |
| `psyche_growth_log` | allow | the numeric snapshots, optionally the last N days |

## Routes (the pane)

`GET /api/modules/psyche/state`, and `POST` for `belief`, `belief/forget`,
`mood`, `goal`, `goal/step`, `curiosity`, `curiosity/answer`, `dream`, `journal`,
`tick`. A Python app answers `/api/modules/<name>/*` exactly as a PowerShell
module did, so the page needs no special case.

## The clock

`every(900)` ages beliefs, decays curiosity, drifts the mood toward baseline and
writes a growth point. A dream pass runs after eight idle hours (at most one per
tick). Both are in-process; if the app is stopped the clock stops, and the next
tick catches up from the timestamps on disk.

## One lesson worth keeping

`goal_step` and `curiosity_pick` used to read the store a second time before
saving, so the edit was applied to a list that was then thrown away: the tool
reported success and the file said otherwise. Read once, change that object,
save it. The test therefore **restarts the app** and re-reads - an in-memory
assertion passes either way. `test_psyche.py` does exactly that, and exercises
every route and tool.
