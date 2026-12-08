"""Smoke test for modules/psyche: start it, exercise every tool and route."""
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
APP = os.path.join(HERE, "app.py")
PORT = 18471
DATA = os.path.join(tempfile.gettempdir(), "psyche-test-data")

if os.path.isdir(DATA):
    shutil.rmtree(DATA)

env = dict(os.environ)
env["PAPY_PORT"] = str(PORT)
env["PAPY_DATA"] = DATA
env["PAPY_HOST"] = "127.0.0.1"

proc = subprocess.Popen([sys.executable, APP], env=env,
                        stdout=subprocess.PIPE, stderr=subprocess.PIPE)
base = "http://127.0.0.1:%d" % PORT


def call(path, payload=None):
    data = None
    headers = {}
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(base + path, data=data, headers=headers)
    with urllib.request.urlopen(req, timeout=10) as resp:
        return json.loads(resp.read().decode())


def tool(name, **args):
    out = call("/tool", {"name": name, "args": args})
    if not out.get("ok"):
        raise AssertionError("%s failed: %s" % (name, out.get("error")))
    return out["result"]


try:
    for _ in range(60):
        try:
            call("/api/health")
            break
        except Exception:
            time.sleep(0.2)
    else:
        raise SystemExit("app never became healthy")

    print("health:", call("/api/health"))

    tools = call("/tools")["tools"]
    print("tools declared:", len(tools), sorted(t["name"] for t in tools))

    print("\n--- empty state ---")
    print(tool("psyche_state"))

    print("\n--- beliefs ---")
    print(tool("psyche_belief_add", text="the operator prefers plain English", confidence=0.8))
    print(tool("psyche_belief_add", text="the box is being wiped", confidence=0.4, source="operator"))
    print(tool("psyche_belief_add", text="the operator prefers plain English", confidence=0.9))
    print(tool("psyche_belief_list"))
    print("filtered:", tool("psyche_belief_list", query="wipe"))

    print("\n--- mood ---")
    print(tool("psyche_mood"))
    print(tool("psyche_mood", valence=-0.4, arousal=0.7, note="the box is misbehaving"))
    print(tool("psyche_mood"))

    print("\n--- goals ---")
    g = tool("psyche_goal_add", text="port psyche to poweragent",
             priority=5, steps="write module; add pane; test it; commit")
    gid = g.split()[0]
    print(g)
    step1 = tool("psyche_goal_step", id=gid)
    step2 = tool("psyche_goal_step", id=gid)
    print(step1, "|", step2)
    assert "1/4" in step1 and "2/4" in step2, "steps did not advance: %s / %s" % (step1, step2)
    print(tool("psyche_goal_list"))

    print("\n--- curiosity ---")
    q = tool("psyche_curiosity_add", question="does the ESP32 board still boot?", score=0.9)
    qid = q.split()[0]
    print(q)
    print(tool("psyche_curiosity_add", question="what else did v1 do that v2 cannot?", score=0.6))
    print("pick:", tool("psyche_curiosity_pick"))
    print("pick again:", tool("psyche_curiosity_pick"))
    picked = json.load(open(os.path.join(DATA, "curiosity.json"), encoding="utf-8"))
    top = sorted(picked, key=lambda i: -float(i.get("score", 0)))[0]
    assert top["picked"] == 2, "pick count did not persist: %s" % top
    print("answer:", tool("psyche_curiosity_answer", id=qid, answer="not known yet"))

    print("\n--- journal + dream ---")
    for line in ("the box has 53 GB of build cache",
                 "four code sets were worth keeping",
                 "the psyche layer was the best of it"):
        print(tool("psyche_journal_add", text=line, tag="rescue"))
    print(tool("psyche_dream"))
    print("dream again (should be identical, within 8h):", tool("psyche_dream")[:40])

    print("\n--- growth ---")
    print(tool("psyche_growth_log", days=7, note="after the port"))

    print("\n--- routes (the pane's calls) ---")
    state = call("/state")
    print("state keys:", sorted(state.keys()))
    print("counts:", state["counts"])
    print("mood:", state["mood"])

    print(call("/belief", {"text": "routes work", "confidence": 0.5})["ok"])
    print(call("/mood", {"valence": 0.3})["ok"])
    print(call("/goal", {"text": "route goal", "priority": 2})["ok"])
    print(call("/curiosity", {"question": "route question"})["ok"])
    print(call("/journal", {"text": "route journal line"})["ok"])
    ticked = call("/tick", {})
    print("tick:", ticked["ok"], ticked["counts"])

    print("\n--- persistence: restart and read it back ---")
    proc.terminate()
    proc.wait(timeout=10)
    proc = subprocess.Popen([sys.executable, APP], env=env,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    for _ in range(60):
        try:
            call("/api/health")
            break
        except Exception:
            time.sleep(0.2)
    after = call("/state")
    print("after restart counts:", after["counts"])
    assert after["counts"]["beliefs"] == state["counts"]["beliefs"] + 1, "beliefs did not persist"
    assert after["counts"]["journal"] == state["counts"]["journal"] + 1, "journal did not persist"

    print("\ndata files:", sorted(os.listdir(DATA)))
    print("\nALL CHECKS PASSED")
finally:
    proc.terminate()
    try:
        out, err = proc.communicate(timeout=10)
    except Exception:
        proc.kill()
        out, err = proc.communicate()
    if err:
        text = err.decode("utf-8", "replace").strip()
        if text:
            print("\n--- STDERR ---\n" + text[-3000:])
