#!/usr/bin/env python3
"""Can Antigravity answer several requests at once? Times one reader alone, three readers at once (one process,
then three processes) and one request holding all three pages. Uses made-up pages; never touches the screen.
About 13 small requests per run. Usage: scripts/compare-parallel.py [model]"""
import json, os, random, subprocess, sys, threading, time

MODEL = sys.argv[1] if len(sys.argv) > 1 else "gemini-helium-low"
CACHE = os.path.expanduser("~/Library/Application Support/Altitude/cache")
SYSTEM = ("You read captured web pages and pull out facts.\n"
          "Do not call any tools, read files, or run commands. Reply with ONE JSON object only.")
TIMEOUT = 60


class Agy:
    """One `agy acp` process, started the way CLIModels.swift does it."""
    def __init__(self):
        self.p = subprocess.Popen(
            ["agy", "acp", "--include-default-customizations=false", "--gemini-dir", CACHE + "/agy-gemini", "--disable-telemetry"],
            cwd=CACHE, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        self.lock, self.n, self.waiting, self.text = threading.Lock(), 0, {}, {}
        threading.Thread(target=self.read, daemon=True).start()
        self.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "daedalus", "version": "1.0"}})

    def send(self, o):
        with self.lock:
            self.p.stdin.write(json.dumps(o) + "\n"); self.p.stdin.flush()

    def read(self):
        for line in self.p.stdout:
            try: o = json.loads(line)
            except ValueError: continue
            if o.get("method") == "session/update":
                u = o["params"]["update"]
                if u.get("sessionUpdate") == "agent_message_chunk":
                    self.text.setdefault(o["params"]["sessionId"], []).append((time.time(), u["content"].get("text", "")))
            elif o.get("method") == "session/request_permission":   # never let it use tools
                self.send({"jsonrpc": "2.0", "id": o["id"], "result": {"outcome": {"outcome": "cancelled"}}})
            elif o.get("id") in self.waiting:
                w = self.waiting[o["id"]]; w[1] = o; w[0].set()

    def call(self, method, params):
        with self.lock:
            self.n += 1; i = self.n
        w = self.waiting[i] = [threading.Event(), None]
        self.send({"jsonrpc": "2.0", "id": i, "method": method, "params": params})
        if not w[0].wait(TIMEOUT): raise RuntimeError(method + ": no answer in time")
        if "error" in w[1]: raise RuntimeError(f"{method}: {w[1]['error'].get('message')}")
        return w[1]["result"]

    def session(self):
        s = self.call("session/new", {"cwd": CACHE, "mcpServers": [], "_meta": {"antigravity": {"systemPrompt": {"append": SYSTEM}}}})["sessionId"]
        self.call("session/set_model", {"sessionId": s, "modelId": MODEL})
        return s


def page():
    """About 2,500 words of filler with one tower's height in the middle."""
    name = random.choice("Arden Belmor Corvane Dunmere Elswick Farrow Galdor Hexley".split()) + f" Tower {random.randint(100, 999)}"
    height = random.randint(150, 800)
    words = "the visitor gallery opened after repairs while local builders studied older plans and steel supplies".split()
    filler = [" ".join(random.choices(words, k=12)).capitalize() + f" in {random.randint(1900, 2020)}." for _ in range(190)]
    filler.insert(random.randint(60, 130), f"The {name} is {height} metres tall to its roof.")
    return name, height, " ".join(filler)


def ask(agy, sid, pages):
    prompt = "\n\n".join(f"PAGE {i + 1}\n{p[2]}" for i, p in enumerate(pages))
    prompt += '\n\nHow tall is each of these in metres: ' + ", ".join(p[0] for p in pages) + '? Reply {"heights": [numbers, in that order]}'
    start = time.time()
    agy.call("session/prompt", {"sessionId": sid, "prompt": [{"type": "text", "text": prompt}]})
    end, chunks = time.time(), agy.text.get(sid, [])
    text = "".join(c for _, c in chunks)
    try: right = json.loads(text[text.index("{"):text.rindex("}") + 1])["heights"] == [p[1] for p in pages]
    except (ValueError, KeyError): right = False
    return start, (chunks[0][0] if chunks else end) - start, end, right


def run(label, jobs):
    """jobs: (agy, pages). Sessions are opened first, so only the answers are timed."""
    ready = [(a, a.session(), pages) for a, pages in jobs]
    out = [None] * len(ready)
    def go(i):
        try: out[i] = ask(*ready[i])
        except Exception as e: out[i] = e
    start = time.time()
    threads = [threading.Thread(target=go, args=(i,)) for i in range(len(ready))]
    [t.start() for t in threads]; [t.join() for t in threads]
    bad = [o for o in out if isinstance(o, Exception)]
    if bad: print(f"{label:32} FAILED: {bad[0]}", flush=True); return
    print(f"{label:32} all done {time.time() - start:5.1f} s | each {' '.join(f'{o[2] - o[0]:.1f}' for o in out)}"
          f" | first word {' '.join(f'{o[1]:.1f}' for o in out)} | right {sum(o[3] for o in out)}/{len(out)}", flush=True)


procs = []
try:
    t = time.time(); procs.append(Agy()); a = procs[0]
    print(f"{MODEL}: start-up {time.time() - t:.1f} s", flush=True)
    t = time.time(); a.session(); print(f"new session {time.time() - t:.1f} s", flush=True)
    one = lambda: run("1 alone", [(a, [page()])])
    three = lambda: run("3 at once, same process", [(a, [page()]) for _ in range(3)])
    joined = lambda: run("3 pages in one request", [(a, [page() for _ in range(3)])])
    for f in (one, three, joined, joined, three, one): f()
    procs += [Agy(), Agy()]
    run("3 at once, separate processes", [(p, [page()]) for p in procs])
finally:
    for p in procs: p.p.terminate()
