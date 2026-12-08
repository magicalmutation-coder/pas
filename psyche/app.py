"""Psyche - the agent's inner life, as a PowerAgent app.

Ported from DebbieBot v1's server-modules (belief-store, emotional-memory,
curiosity-shelf, goal-engine, initiative-engine, dream-engine, growth-loop),
which were JavaScript wired into a WhatsApp assistant. The machinery is the
same - confidence that decays, a mood that drifts, a queue it picks from, a
nightly consolidation - but the storage is JSON beside the app and the entry
points are tools the agent calls and routes the pane calls.

Six stores, each its own file in the app's data folder:
    beliefs.json   claim, confidence 0..1, source, hits, touched
    mood.json      valence -1..1, arousal 0..1, label, note, last 50 changes
    goals.json     goal with ordered steps, priority, status, ageing
    curiosity.json questions with a score, answered or open
    dreams.json    the last 60 cycles: fragments, theme, tension, insight
    journal.json   free lines, with the tag they were filed under
    growth.json    a numeric snapshot taken on every tick and dream

Nothing here calls a model. The agent writes beliefs and dreams are assembled
from words that are already there, which is the point: the pane shows thinking
the operator can audit rather than prose invented on the spot.
"""

import datetime
import os
import random
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from papyapp import App, json_response

app = App("psyche", version="1.0", label="Psyche",
          description="Beliefs, mood, goals, curiosity, dreams and growth for the agent.")

CAPS = {
    "beliefs": 150,
    "goals": 60,
    "curiosity": 120,
    "dreams": 60,
    "journal": 600,
    "growth": 720,
    "mood_history": 50,
}

BASELINE = {"valence": 0.15, "arousal": 0.35}
DECAY_PER_DAY = 0.02          # belief confidence lost per day untouched
CURIOSITY_DECAY_PER_DAY = 0.01
DREAM_GAP_HOURS = 8
GOAL_STALE_DAYS = 14

STOPWORDS = {
    "the", "a", "an", "and", "or", "but", "if", "then", "than", "that", "this",
    "these", "those", "is", "are", "was", "were", "be", "been", "being", "to",
    "of", "in", "on", "at", "for", "with", "from", "by", "it", "its", "as",
    "we", "i", "you", "he", "she", "they", "them", "his", "her", "our", "my",
    "not", "no", "yes", "do", "does", "did", "have", "has", "had", "will",
    "would", "can", "could", "should", "about", "into", "over", "after",
    "before", "when", "what", "who", "how", "why", "where", "which", "so",
    "up", "out", "just", "more", "most", "some", "any", "all", "one", "two",
}


# ---------------------------------------------------------------- small helpers
def now():
    return datetime.datetime.now(datetime.timezone.utc)


def iso(when=None):
    return (when or now()).strftime("%Y-%m-%dT%H:%M:%SZ")


def parse_stamp(text):
    try:
        return datetime.datetime.strptime(str(text), "%Y-%m-%dT%H:%M:%SZ").replace(
            tzinfo=datetime.timezone.utc)
    except Exception:
        return None


def days_since(stamp):
    when = parse_stamp(stamp)
    if not when:
        return 0.0
    return max(0.0, (now() - when).total_seconds() / 86400.0)


def clamp(value, low, high):
    return max(low, min(high, value))


def new_id(prefix):
    return "%s-%s" % (prefix, os.urandom(3).hex())


def load(name, default):
    value = app.read_json(name + ".json", default)
    return default if value is None else value


def save(name, value):
    app.write_json(name + ".json", value)


def words(text):
    return [w for w in re.findall(r"[a-z][a-z'-]{2,}", (text or "").lower())
            if w not in STOPWORDS]


def short(text, cap=90):
    text = " ".join(str(text or "").split())
    return text if len(text) <= cap else text[:cap - 1] + "\u2026"


# --------------------------------------------------------------------- beliefs
def belief_items():
    return load("beliefs", [])


def belief_score(item):
    return float(item.get("confidence", 0.0)) * (1.0 + 0.05 * float(item.get("hits", 1)))


def belief_add(text, confidence=0.6, source="operator"):
    text = " ".join(str(text or "").split())
    if not text:
        raise ValueError("belief text is required")
    try:
        confidence = clamp(float(confidence), 0.0, 1.0)
    except Exception:
        confidence = 0.6

    items = belief_items()
    low = text.lower()
    for item in items:
        if item.get("text", "").strip().lower() == low:
            item["confidence"] = max(float(item.get("confidence", 0.0)), confidence)
            item["hits"] = int(item.get("hits", 1)) + 1
            item["touched"] = iso()
            if source:
                item["source"] = source
            save("beliefs", items)
            return item

    item = {
        "id": new_id("b"),
        "text": text,
        "confidence": confidence,
        "source": source or "operator",
        "hits": 1,
        "created": iso(),
        "touched": iso(),
    }
    items.append(item)
    if len(items) > CAPS["beliefs"]:
        items.sort(key=belief_score, reverse=True)
        del items[CAPS["beliefs"]:]
    save("beliefs", items)
    return item


def belief_decay():
    items = belief_items()
    changed = 0
    for item in items:
        lost = DECAY_PER_DAY * days_since(item.get("touched"))
        if lost <= 0:
            continue
        before = float(item.get("confidence", 0.0))
        after = round(clamp(before - lost, 0.02, 0.99), 3)
        if after != before:
            item["confidence"] = after
            changed += 1
    if changed:
        save("beliefs", items)
    return changed


# ------------------------------------------------------------------------ mood
def mood_state():
    state = load("mood", {})
    if not state:
        state = {
            "valence": BASELINE["valence"],
            "arousal": BASELINE["arousal"],
            "label": mood_label(BASELINE["valence"], BASELINE["arousal"]),
            "note": "",
            "updated": iso(),
            "history": [],
        }
    return state


def mood_label(valence, arousal):
    if valence >= 0.35 and arousal >= 0.55:
        return "buoyant"
    if valence >= 0.35:
        return "content"
    if valence <= -0.35 and arousal >= 0.55:
        return "alarmed"
    if valence <= -0.35:
        return "flat"
    if arousal >= 0.6:
        return "curious"
    return "steady"


def mood_set(valence=None, arousal=None, note=""):
    state = mood_state()
    if valence is not None:
        state["valence"] = round(clamp(float(valence), -1.0, 1.0), 3)
    if arousal is not None:
        state["arousal"] = round(clamp(float(arousal), 0.0, 1.0), 3)
    if note:
        state["note"] = " ".join(str(note).split())[:240]
    state["label"] = mood_label(state["valence"], state["arousal"])
    state["updated"] = iso()
    history = state.get("history") or []
    history.append({
        "at": state["updated"],
        "valence": state["valence"],
        "arousal": state["arousal"],
        "label": state["label"],
        "note": state["note"],
    })
    state["history"] = history[-CAPS["mood_history"]:]
    save("mood", state)
    return state


def mood_drift():
    state = mood_state()
    moved = False
    for key, base in BASELINE.items():
        current = float(state.get(key, base))
        nxt = round(current + (base - current) * 0.05, 4)
        if abs(nxt - current) >= 0.0005:
            state[key] = nxt
            moved = True
    if moved:
        state["label"] = mood_label(state["valence"], state["arousal"])
        state["updated"] = iso()
        save("mood", state)
    return moved


# ----------------------------------------------------------------------- goals
def goal_items():
    return load("goals", [])


def goal_add(text, priority=3, steps=None):
    text = " ".join(str(text or "").split())
    if not text:
        raise ValueError("goal text is required")
    try:
        priority = int(clamp(float(priority), 1, 5))
    except Exception:
        priority = 3
    step_list = []
    if isinstance(steps, str):
        steps = [s for s in steps.split(";")]
    for step in (steps or []):
        step = " ".join(str(step).split())
        if step:
            step_list.append({"text": step, "done": False})
    goal = {
        "id": new_id("g"),
        "text": text,
        "priority": priority,
        "status": "open",
        "created": iso(),
        "touched": iso(),
        "steps": step_list,
    }
    items = goal_items()
    items.append(goal)
    if len(items) > CAPS["goals"]:
        items = [g for g in items if g.get("status") == "open"][-CAPS["goals"]:]
    save("goals", items)
    return goal


def goal_find(goal_id):
    for goal in goal_items():
        if goal.get("id") == goal_id:
            return goal
    return None


def goal_step(goal_id, text="", done=None):
    # Load once and save that same list. Re-reading with goal_items() before the
    # save would drop the edit: the fresh list holds different objects.
    items = goal_items()
    goal = next((g for g in items if g.get("id") == goal_id), None)
    if not goal:
        raise ValueError("no goal with id " + str(goal_id))
    text = " ".join(str(text or "").split())
    steps = goal.setdefault("steps", [])
    if text:
        steps.append({"text": text, "done": bool(done)})
    else:
        for step in steps:
            if not step.get("done"):
                step["done"] = True
                break
        else:
            raise ValueError("every step is already done; add a new one")
    goal["touched"] = iso()
    if steps and all(step.get("done") for step in steps):
        goal["status"] = "done"
    save("goals", items)
    return goal


def goal_age():
    items = goal_items()
    changed = 0
    for goal in items:
        if goal.get("status") != "open":
            continue
        idle = days_since(goal.get("touched"))
        if idle >= GOAL_STALE_DAYS and goal.get("stale") is not True:
            goal["stale"] = True
            goal["staleNote"] = "untouched %d days" % int(idle)
            changed += 1
    if changed:
        save("goals", items)
    return changed


# ------------------------------------------------------------------- curiosity
def curiosity_items():
    return load("curiosity", [])


def curiosity_add(question, score=0.5, source="agent"):
    question = " ".join(str(question or "").split())
    if not question:
        raise ValueError("a question is required")
    try:
        score = clamp(float(score), 0.0, 1.0)
    except Exception:
        score = 0.5
    item = {
        "id": new_id("q"),
        "question": question,
        "score": score,
        "source": source or "agent",
        "status": "open",
        "created": iso(),
        "touched": iso(),
    }
    items = curiosity_items()
    items.append(item)
    if len(items) > CAPS["curiosity"]:
        open_items = [i for i in items if i.get("status") == "open"]
        open_items.sort(key=lambda i: i.get("score", 0), reverse=True)
        keep = open_items[:CAPS["curiosity"]]
        items = keep + [i for i in items if i.get("status") != "open"]
    save("curiosity", items)
    return item


def curiosity_pick():
    items = curiosity_items()
    open_items = [i for i in items if i.get("status") == "open"]
    if not open_items:
        return None
    open_items.sort(key=lambda i: float(i.get("score", 0)), reverse=True)
    chosen = open_items[0]
    chosen["picked"] = int(chosen.get("picked", 0)) + 1
    chosen["touched"] = iso()
    save("curiosity", items)
    return chosen


def curiosity_answer(curiosity_id, answer=""):
    items = curiosity_items()
    for item in items:
        if item.get("id") == curiosity_id:
            item["status"] = "answered"
            item["answer"] = " ".join(str(answer or "").split())[:400]
            item["touched"] = iso()
            save("curiosity", items)
            return item
    raise ValueError("no question with id " + str(curiosity_id))


def curiosity_decay():
    items = curiosity_items()
    changed = 0
    for item in items:
        if item.get("status") != "open":
            continue
        before = float(item.get("score", 0.0))
        after = round(clamp(before - CURIOSITY_DECAY_PER_DAY * days_since(item.get("touched")), 0.0, 1.0), 3)
        if after != before:
            item["score"] = after
            changed += 1
    if changed:
        save("curiosity", items)
    return changed


# ----------------------------------------------------------------------- dreams
def dream_items():
    return load("dreams", [])


def dream_cycle(force=False):
    """One consolidation pass: three fragments, one theme, one tension."""
    dreams = dream_items()
    if dreams and not force:
        if days_since(dreams[-1].get("at")) * 24.0 < DREAM_GAP_HOURS:
            return dreams[-1]

    pool = []
    for entry in load("journal", [])[-25:]:
        pool.append(("journal", entry.get("text", "")))
    for goal in goal_items():
        if goal.get("status") == "open":
            pool.append(("goal", goal.get("text", "")))
    for item in belief_items():
        if float(item.get("confidence", 0)) < 0.6:
            pool.append(("belief", item.get("text", "")))

    if len(pool) < 3:
        return None

    random.shuffle(pool)
    fragments = [{"kind": kind, "text": short(text, 140)} for kind, text in pool[:3]]

    tally = {}
    for kind, text in pool:
        for word in words(text):
            tally[word] = tally.get(word, 0) + 1
    theme = sorted(tally.items(), key=lambda pair: pair[1], reverse=True)
    theme = theme[0][0] if theme else "quiet"

    uncertain = [b for b in belief_items() if float(b.get("confidence", 1)) < 0.5]
    uncertain.sort(key=lambda b: float(b.get("confidence", 1)))
    tension = short(uncertain[0].get("text", ""), 120) if uncertain else ""

    open_goals = [g for g in goal_items() if g.get("status") == "open"]
    open_goals.sort(key=lambda g: (-int(g.get("priority", 3)), g.get("touched", "")))
    next_goal = short(open_goals[0].get("text", ""), 110) if open_goals else ""

    bits = []
    if tension:
        bits.append("%s is less certain than it was" % tension)
    if next_goal:
        bits.append("%s is still waiting" % next_goal)
    if not bits:
        bits.append("nothing is pressing")
    insight = "%s keeps returning; %s." % (theme, "; ".join(bits))

    dream = {
        "id": new_id("d"),
        "at": iso(),
        "theme": theme,
        "tension": tension,
        "next": next_goal,
        "fragments": fragments,
        "insight": insight,
    }
    dreams.append(dream)
    save("dreams", dreams[-CAPS["dreams"]:])
    growth_snapshot("dream", theme)
    return dream


# ----------------------------------------------------------------------- growth
def growth_items():
    return load("growth", [])


def growth_counts():
    return {
        "beliefs": len(belief_items()),
        "goals_open": len([g for g in goal_items() if g.get("status") == "open"]),
        "curiosity_open": len([i for i in curiosity_items() if i.get("status") == "open"]),
        "dreams": len(dream_items()),
        "journal": len(load("journal", [])),
    }


def growth_snapshot(metric="tick", note=""):
    items = growth_items()
    row = {"at": iso(), "metric": metric, "note": " ".join(str(note or "").split())[:120]}
    row.update(growth_counts())
    items.append(row)
    save("growth", items[-CAPS["growth"]:])
    return row


def growth_report(days=7):
    items = growth_items()
    if not items:
        return {"from": None, "to": None, "delta": {}, "rows": 0}
    cutoff = now() - datetime.timedelta(days=days)
    window = [i for i in items if (parse_stamp(i.get("at")) or now()) >= cutoff]
    first = window[0] if window else items[0]
    last = items[-1]
    delta = {}
    for key in ("beliefs", "goals_open", "curiosity_open", "dreams", "journal"):
        delta[key] = int(last.get(key, 0)) - int(first.get(key, 0))
    return {"from": first.get("at"), "to": last.get("at"), "delta": delta, "rows": len(window)}


# ------------------------------------------------------------------------- tick
def tick():
    """Decay, drift and ageing. Cheap, idempotent, safe to run often."""
    belief_decay()
    mood_drift()
    curiosity_decay()
    goal_age()
    growth_snapshot("tick")
    dream_cycle(force=False)


app.every(900, tick)
app.every(3600, lambda: dream_cycle(force=False))


# ------------------------------------------------------------------------ tools
def tool_text_state():
    state = mood_state()
    beliefs = sorted(belief_items(), key=lambda b: float(b.get("confidence", 0)), reverse=True)
    goals = [g for g in goal_items() if g.get("status") == "open"]
    open_q = [i for i in curiosity_items() if i.get("status") == "open"]
    dreams = dream_items()
    lines = [
        "mood: %s (valence %.2f, arousal %.2f)%s" % (
            state.get("label", "steady"), float(state.get("valence", 0)),
            float(state.get("arousal", 0)),
            (" - " + state["note"]) if state.get("note") else ""),
        "beliefs: %d (%d under 0.5 confidence)" % (
            len(beliefs), len([b for b in beliefs if float(b.get("confidence", 0)) < 0.5])),
        "goals open: %d, curiosity open: %d, dreams: %d, journal: %d" % (
            len(goals), len(open_q), len(dreams), len(load("journal", []))),
    ]
    if goals:
        goals.sort(key=lambda g: (-int(g.get("priority", 3)), g.get("touched", "")))
        lines.append("next goal: " + short(goals[0].get("text", ""), 100))
    if open_q:
        top = sorted(open_q, key=lambda i: float(i.get("score", 0)), reverse=True)[0]
        lines.append("next question: " + short(top.get("question", ""), 100))
    if dreams:
        lines.append("last dream: " + short(dreams[-1].get("insight", ""), 140))
    return "\n".join(lines)


@app.tool("psyche_state", policy="allow",
          description="Read the inner state in one go: mood, how many beliefs and how many are uncertain, open goals and the next one, the top open question, and the last dream's insight. Call this before answering anything where continuity matters.",
          parameters={"type": "object", "properties": {}})
def t_state(args):
    return tool_text_state()


@app.tool("psyche_belief_add", policy="allow",
          description="Record something the agent now treats as true, with a confidence from 0 to 1. Adding a claim that already exists raises its confidence and counts a hit instead of duplicating it.",
          parameters={"type": "object", "properties": {
              "text": {"type": "string", "description": "The claim, in one sentence."},
              "confidence": {"type": "number", "description": "0 to 1; default 0.6."},
              "source": {"type": "string", "description": "Where it came from: operator, mail, web, inference."},
          }, "required": ["text"]})
def t_belief_add(args):
    item = belief_add(args.get("text"), args.get("confidence", 0.6), args.get("source", "agent"))
    return "%s  (confidence %.2f, hits %d)" % (short(item["text"]), item["confidence"], item["hits"])


@app.tool("psyche_belief_list", policy="allow",
          description="List beliefs by confidence, highest first, optionally filtered by a word in the claim.",
          parameters={"type": "object", "properties": {
              "query": {"type": "string", "description": "Only claims containing this text."},
              "limit": {"type": "integer", "description": "Default 20, max 60."},
          }})
def t_belief_list(args):
    query = str(args.get("query", "")).lower()
    try:
        limit = int(clamp(float(args.get("limit", 20)), 1, 60))
    except Exception:
        limit = 20
    items = [b for b in belief_items() if not query or query in b.get("text", "").lower()]
    items.sort(key=lambda b: float(b.get("confidence", 0)), reverse=True)
    if not items:
        return "no beliefs match"
    return "\n".join("%s  %.2f  %s" % (b["id"], float(b["confidence"]), short(b["text"], 120))
                     for b in items[:limit])


@app.tool("psyche_belief_forget", policy="ask",
          description="Remove a belief by id. Ask first: this is the only destructive tool here.",
          parameters={"type": "object", "properties": {
              "id": {"type": "string", "description": "The belief id, e.g. b-1a2b3c."},
          }, "required": ["id"]})
def t_belief_forget(args):
    items = belief_items()
    keep = [b for b in items if b.get("id") != args.get("id")]
    if len(keep) == len(items):
        raise ValueError("no belief with that id")
    save("beliefs", keep)
    return "forgotten"


@app.tool("psyche_mood", policy="allow",
          description="Read the mood, or move it: pass valence (-1 bad to 1 good) and/or arousal (0 calm to 1 alert) with a short note saying why. Without arguments it returns the current mood.",
          parameters={"type": "object", "properties": {
              "valence": {"type": "number"},
              "arousal": {"type": "number"},
              "note": {"type": "string"},
          }})
def t_mood(args):
    if args.get("valence") is None and args.get("arousal") is None and not args.get("note"):
        state = mood_state()
        return "%s (valence %.2f, arousal %.2f)%s" % (
            state.get("label"), float(state.get("valence", 0)), float(state.get("arousal", 0)),
            (" - " + state["note"]) if state.get("note") else "")
    state = mood_set(args.get("valence"), args.get("arousal"), args.get("note", ""))
    return "%s (valence %.2f, arousal %.2f)%s" % (
        state["label"], state["valence"], state["arousal"],
        (" - " + state["note"]) if state.get("note") else "")


@app.tool("psyche_goal_add", policy="allow",
          description="Add a goal with an optional ordered list of steps, separated by semicolons.",
          parameters={"type": "object", "properties": {
              "text": {"type": "string", "description": "The goal, in one sentence."},
              "priority": {"type": "integer", "description": "1 low to 5 high; default 3."},
              "steps": {"type": "string", "description": "Steps separated by ';'."},
          }, "required": ["text"]})
def t_goal_add(args):
    goal = goal_add(args.get("text"), args.get("priority", 3), args.get("steps"))
    return "%s  %s (priority %d, %d steps)" % (goal["id"], short(goal["text"]), goal["priority"], len(goal["steps"]))


@app.tool("psyche_goal_step", policy="allow",
          description="Advance a goal: with no text it ticks the next unfinished step and closes the goal when the last one is done; with text it adds a new step.",
          parameters={"type": "object", "properties": {
              "id": {"type": "string"},
              "text": {"type": "string", "description": "A new step to add instead of ticking one."},
          }, "required": ["id"]})
def t_goal_step(args):
    goal = goal_step(args.get("id"), args.get("text", ""))
    done = len([s for s in goal.get("steps", []) if s.get("done")])
    return "%s  %d/%d steps, status %s" % (short(goal["text"]), done, len(goal.get("steps", [])), goal["status"])


@app.tool("psyche_goal_list", policy="allow",
          description="List goals with their steps. Defaults to open ones; status may be open, done or all.",
          parameters={"type": "object", "properties": {
              "status": {"type": "string", "description": "open (default), done or all."},
          }})
def t_goal_list(args):
    want = str(args.get("status", "open")).lower()
    items = goal_items()
    if want in ("open", "done"):
        items = [g for g in items if g.get("status") == want]
    items.sort(key=lambda g: (-int(g.get("priority", 3)), g.get("touched", "")))
    if not items:
        return "no goals"
    out = []
    for goal in items[:30]:
        out.append("%s  p%d  %s  [%s]%s" % (
            goal["id"], int(goal.get("priority", 3)), short(goal["text"], 100),
            goal.get("status"), "  STALE" if goal.get("stale") else ""))
        for step in goal.get("steps", [])[:8]:
            out.append("    %s %s" % ("[x]" if step.get("done") else "[ ]", short(step.get("text", ""), 90)))
    return "\n".join(out)


@app.tool("psyche_curiosity_add", policy="allow",
          description="Put a question on the curiosity shelf, with a score 0 to 1 for how much it matters. The shelf is what the agent picks its next question from.",
          parameters={"type": "object", "properties": {
              "question": {"type": "string"},
              "score": {"type": "number", "description": "0 to 1; default 0.5."},
          }, "required": ["question"]})
def t_curiosity_add(args):
    item = curiosity_add(args.get("question"), args.get("score", 0.5))
    return "%s  %s (score %.2f)" % (item["id"], short(item["question"]), item["score"])


@app.tool("psyche_curiosity_pick", policy="allow",
          description="Pick the highest-scoring open question and mark it as picked. This is what 'what should I look into next' should use instead of inventing a question.",
          parameters={"type": "object", "properties": {}})
def t_curiosity_pick(args):
    item = curiosity_pick()
    if not item:
        return "the shelf is empty"
    return "%s  %s (score %.2f, picked %d times)" % (
        item["id"], item["question"], float(item.get("score", 0)), int(item.get("picked", 0)))


@app.tool("psyche_curiosity_answer", policy="allow",
          description="Answer an open question by id, with the answer that satisfied it.",
          parameters={"type": "object", "properties": {
              "id": {"type": "string"},
              "answer": {"type": "string"},
          }, "required": ["id"]})
def t_curiosity_answer(args):
    item = curiosity_answer(args.get("id"), args.get("answer", ""))
    return "answered: " + short(item["question"], 100)


@app.tool("psyche_dream", policy="allow",
          description="Run a dream cycle now: three fragments drawn from the journal, open goals and uncertain beliefs, the word that keeps returning, the least certain claim, and one insight. Returns the insight.",
          parameters={"type": "object", "properties": {}})
def t_dream(args):
    dream = dream_cycle(force=True)
    if not dream:
        return "not enough to dream on: add journal lines, goals or beliefs first"
    return "theme: %s\n%s" % (dream["theme"], dream["insight"])


@app.tool("psyche_journal_add", policy="allow",
          description="Write a line in the journal. These are the fragments the dream cycle draws from, so write what happened rather than what it meant.",
          parameters={"type": "object", "properties": {
              "text": {"type": "string"},
              "tag": {"type": "string", "description": "Optional label, e.g. work, family, idea."},
          }, "required": ["text"]})
def t_journal_add(args):
    text = " ".join(str(args.get("text", "")).split())
    if not text:
        raise ValueError("text is required")
    items = load("journal", [])
    items.append({"at": iso(), "text": text[:1200], "tag": str(args.get("tag", "")).strip()[:40]})
    save("journal", items[-CAPS["journal"]:])
    return "noted (%d lines)" % len(items[-CAPS["journal"]:])


@app.tool("psyche_journal_recent", policy="allow",
          description="The newest journal lines, newest first.",
          parameters={"type": "object", "properties": {
              "limit": {"type": "integer", "description": "Default 10, max 40."},
          }})
def t_journal_recent(args):
    try:
        limit = int(clamp(float(args.get("limit", 10)), 1, 40))
    except Exception:
        limit = 10
    items = load("journal", [])
    if not items:
        return "the journal is empty"
    return "\n".join("%s  %s%s" % (i.get("at", "")[:16], ("[" + i["tag"] + "] ") if i.get("tag") else "",
                                   short(i.get("text", ""), 200))
                     for i in reversed(items[-limit:]))


@app.tool("psyche_growth_log", policy="allow",
          description="Record what changed and read the trend: counts of beliefs, open goals, open questions, dreams and journal lines now, with the change over the last N days.",
          parameters={"type": "object", "properties": {
              "days": {"type": "integer", "description": "Window for the delta; default 7."},
              "note": {"type": "string", "description": "Optional line to record with the snapshot."},
          }})
def t_growth_log(args):
    try:
        days = int(clamp(float(args.get("days", 7)), 1, 365))
    except Exception:
        days = 7
    growth_snapshot("log", args.get("note", ""))
    report = growth_report(days)
    counts = growth_counts()
    parts = ["%s %d" % (k.replace("_", " "), v) for k, v in sorted(counts.items())]
    delta = ", ".join("%s %+d" % (k.replace("_", " "), v) for k, v in sorted(report["delta"].items()))
    return "now: " + ", ".join(parts) + "\nlast %d days: %s" % (days, delta or "no change recorded")


# ----------------------------------------------------------------------- routes
def store_payload():
    state = mood_state()
    beliefs = sorted(belief_items(), key=lambda b: float(b.get("confidence", 0)), reverse=True)
    goals = goal_items()
    goals.sort(key=lambda g: (g.get("status") != "open", -int(g.get("priority", 3)), g.get("touched", "")))
    questions = sorted(curiosity_items(), key=lambda i: (i.get("status") != "open", -float(i.get("score", 0))))
    return {
        "ok": True,
        "mood": {k: state.get(k) for k in ("valence", "arousal", "label", "note", "updated")},
        "beliefs": beliefs[:80],
        "goals": goals[:40],
        "curiosity": questions[:80],
        "dreams": list(reversed(dream_items()[-12:])),
        "journal": list(reversed(load("journal", [])[-20:])),
        "growth": growth_report(7),
        "counts": growth_counts(),
    }


@app.route("GET", "/state")
def r_state(req):
    return store_payload()


@app.route("POST", "/belief")
def r_belief(req):
    body = req.json or {}
    return {"ok": True, "belief": belief_add(body.get("text"), body.get("confidence", 0.6),
                                             body.get("source", "operator"))}


@app.route("POST", "/belief/forget")
def r_belief_forget(req):
    body = req.json or {}
    items = belief_items()
    keep = [b for b in items if b.get("id") != body.get("id")]
    save("beliefs", keep)
    return {"ok": len(keep) != len(items)}


@app.route("POST", "/mood")
def r_mood(req):
    body = req.json or {}
    return {"ok": True, "mood": mood_set(body.get("valence"), body.get("arousal"), body.get("note", ""))}


@app.route("POST", "/goal")
def r_goal(req):
    body = req.json or {}
    return {"ok": True, "goal": goal_add(body.get("text"), body.get("priority", 3), body.get("steps"))}


@app.route("POST", "/goal/step")
def r_goal_step(req):
    body = req.json or {}
    return {"ok": True, "goal": goal_step(body.get("id"), body.get("text", ""))}


@app.route("POST", "/curiosity")
def r_curiosity(req):
    body = req.json or {}
    return {"ok": True, "question": curiosity_add(body.get("question"), body.get("score", 0.5),
                                                  body.get("source", "operator"))}


@app.route("POST", "/curiosity/answer")
def r_curiosity_answer(req):
    body = req.json or {}
    return {"ok": True, "question": curiosity_answer(body.get("id"), body.get("answer", ""))}


@app.route("POST", "/dream")
def r_dream(req):
    dream = dream_cycle(force=True)
    return {"ok": dream is not None, "dream": dream}


@app.route("POST", "/journal")
def r_journal(req):
    body = req.json or {}
    text = " ".join(str(body.get("text", "")).split())
    if not text:
        return {"ok": False, "error": "text is required"}
    items = load("journal", [])
    items.append({"at": iso(), "text": text[:1200], "tag": str(body.get("tag", "")).strip()[:40]})
    save("journal", items[-CAPS["journal"]:])
    return {"ok": True, "lines": len(items[-CAPS["journal"]:])}


@app.route("POST", "/tick")
def r_tick(req):
    tick()
    return {"ok": True, "counts": growth_counts()}


if __name__ == "__main__":
    app.serve()
