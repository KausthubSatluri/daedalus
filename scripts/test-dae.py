#!/usr/bin/env python3
"""Tries scripts/dae on real apps, in the background, and checks each result without it (AppleScript, files, the page itself).
Works only on what it makes: a folder in /tmp, a local web page in its own Safari window, an unsaved TextEdit document, Calculator.
The parts run at the same time; about 20 s in all. Nothing here sends or deletes anything of the user's.   scripts/test-dae.py [part...]"""
import concurrent.futures, http.server, json, os, shutil, subprocess, sys, tempfile, threading, time

HERE = os.path.dirname(os.path.abspath(__file__))
results = []


def dae(*a, **k):
    p = subprocess.run([HERE + "/dae", *a, "--json"], capture_output=True, text=True, timeout=k.get("t", 40))
    try: r = json.loads(p.stdout.strip().split("\n")[-1])
    except ValueError: r = {"ok": False, "error": (p.stdout + p.stderr)[-300:]}
    r["code"] = p.returncode
    return r


def osa(s):
    p = subprocess.run(["osascript", "-e", s], capture_output=True, text=True, timeout=20)
    return p.stdout.strip() if p.returncode == 0 else "ERROR " + p.stderr.strip()


def check(ok, what, got=""):
    results.append(bool(ok)); print(("ok    " if ok else "WRONG ") + what + ("" if ok else f"   got: {str(got)[:400]}"), flush=True)


def front(): return dae("state")["text"].split("\n")[0]


def number(app, name, role, *more):
    for line in dae("look", app, "--find", name, *more).get("text", "").split("\n"):
        w = line.split(" ", 2)
        if len(w) > 1 and line.split(" ", 1)[1].startswith(role + " "): return w[0]
    return "e0"


def calculator():
    was = subprocess.run(["pgrep", "-x", "Calculator"], capture_output=True).returncode == 0
    subprocess.run(["open", "-g", "-a", "Calculator"]); dae("wait", "Calculator", "--text", "Equals", "--timeout", "8")
    for name in ("Clear", "All Clear"): dae("press", name, "Calculator", "--role", "button", "--quiet")   # which one it is depends on what's shown
    steps = [{"do": "press", "app": "Calculator", "name": n, "role": "button", "quiet": True} for n in ("1", "2", "Multiply", "9", "Equals")]
    t = time.time(); r = dae("batch", json.dumps(steps)); took = time.time() - t
    shown = dae("read", "Calculator").get("text", "")
    check(r["ok"] and "\n108\n" in shown, "Calculator: 12 x 9 is 108", r)
    check(took < 1.5, f"Calculator: five presses in {took:.2f} s", took)
    if not was: osa('tell application "Calculator" to quit')


def textedit():
    subprocess.run(["open", "-g", "-a", "TextEdit"]); time.sleep(0.5)
    before = int(osa('tell application "TextEdit" to count documents') or 0)
    r = dae("menu", "TextEdit", "File", "New"); check(r["ok"], "TextEdit: File > New", r)
    text = "Dae check 42\nsecond line, ünï 🙂"
    n = next((l.split()[0] for l in dae("look", "TextEdit")["text"].split("\n") if " text area" in l), "e0")
    r = dae("set", n, text); got = osa('tell application "TextEdit" to get text of front document')
    check(r["ok"] and got == text, "TextEdit: text set exactly", (r, got))
    if got == text:   # only ever closes the document it made
        osa('tell application "TextEdit" to close front document saving no')
    check(int(osa('tell application "TextEdit" to count documents') or 0) == before, "TextEdit: its document closed again")


def finder():
    d = tempfile.mkdtemp(prefix="dae-check-", dir="/tmp"); name = os.path.basename(d)
    for i in range(3): open(f"{d}/file{i}.txt", "w").write("x" * (i + 1))
    subprocess.run(["open", "-g", d]); r = dae("wait", "Finder", "--window", name, "--text", "file2.txt", "--timeout", "8"); check(r["ok"], "Finder: a new folder's files are listed", r)
    threading.Timer(1, lambda: open(f"{d}/late.txt", "w").close()).start()
    r = dae("wait", "Finder", "--window", name, "--text", "late.txt", "--timeout", "10"); check(r["ok"], "Finder: waits for a file that appears", r)
    r = dae("press", "file1.txt", "Finder", "--window", name); picked = osa('tell application "Finder" to get name of (item 1 of (get selection))')
    check(r["ok"] and picked == "file1.txt", "Finder: selects a file", (r, picked))
    # Its own window, by number, and before the folder goes: one deleted under an open window leaves it showing /tmp.
    win = osa(f'tell application "Finder" to get id of (first Finder window whose name is "{name}")')
    if win.isdigit(): osa(f'tell application "Finder" to close Finder window id {win}')
    check(win.isdigit() and name not in osa('tell application "Finder" to get name of every window'), "Finder: its window closed again", win)
    shutil.rmtree(d)


def safari():
    class H(http.server.SimpleHTTPRequestHandler):
        def __init__(self, *a): super().__init__(*a, directory=HERE + "/fixtures")
        def log_message(self, *a): pass
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H); threading.Thread(target=server.serve_forever, daemon=True).start()
    url = f"http://127.0.0.1:{server.server_port}/form.html"
    win = osa(f'tell application "Safari"\nmake new document with properties {{URL:"{url}"}}\nreturn id of front window\nend tell')
    w = ("--window", "Dae form")
    try:
        r = dae("wait", "Safari", *w, "--text", "Trip form", "--timeout", "10"); check(r["ok"], "Safari: page read", r)
        subprocess.run(["open", "-a", "Finder"]); time.sleep(0.4); was = front()
        for r in (dae("set", "Name", "Maya Test", "Safari", *w), dae("set", "Notes", "two\nlines", "Safari", *w), dae("set", "How many", "8", "Safari", *w), dae("press", "Newsletter", "Safari", *w, "--role", "checkbox"),
                  dae("press", "Aisle seat", "Safari", *w, "--role", "option")): check(r["ok"], "Safari: " + r.get("text", r.get("error", "")).split("\n")[0][:60], r)
        check(front() == was, "Safari: stayed in the background", front())
        r = dae("press", "City", "Safari", *w, "--role", "popup"); r2 = dae("press", "Pittsburgh", "Safari", *w); check(r["ok"] and r2["ok"], "Safari: dropdown by hand", (r, r2))
        r = dae("set", "City", "Dallas", "Safari", *w); check(r["ok"], "Safari: dropdown in one go", r)
        r = dae("set", "City", "Atlantis", "Safari", *w); check(not r["ok"] and "Pittsburgh" in r["error"], "Safari: a choice that isn't there", r)
        r = dae("set", "PIN", "1234", "Safari", *w); check(not r["ok"] and "person" in r["error"], "Safari: password fields are refused", r)
        r = dae("press", "Keep draft", "Safari", *w); got = r.get("text", "")
        got = got[got.find("Saved: ") + 7:].split("\n")[0].rstrip('"')
        try: v = json.loads(got)
        except ValueError: v = {}
        check((v.get("name"), v.get("notes"), v.get("city"), v.get("news"), v.get("r"), v.get("n")) == ("Maya Test", "two\nlines", "Dallas", "on", "b", "8"), "Safari: the page got every value", r)
        dae("press", "Load slowly", "Safari", *w, "--quiet"); t = time.time(); r = dae("wait", "Safari", *w, "--text", "Loaded after", "--timeout", "6"); check(r["ok"] and time.time() - t < 3, "Safari: waits for a slow page", r)
    finally:
        if win.isdigit(): osa(f'tell application "Safari" to close (every window whose id is {win})')
        server.shutdown()


def errors():
    r = dae("press", "7", "Finder"); check("look first" not in r.get("error", "look first"), "a name that is a number isn't an element number", r)
    r = dae("press", "e99999999"); check(r["code"] == 1 and "look first" in r["error"], "unknown number", r)
    r = dae("look", "No Such App"); check(r["code"] == 1 and "isn't running" in r["error"], "app that isn't running", r)
    r = dae("wait", "Finder", "--text", "zzqqzz", "--timeout", "1"); check(r["code"] == 3, "a wait that runs out", r)
    r = dae("system", "battery"); check(r["ok"] and "%" in r["text"], "instant facts", r)
    r = dae("system", "make me a sandwich"); check(not r["ok"], "not an instant command", r)


def watching():
    d = tempfile.mkdtemp(prefix="dae-watch-", dir="/tmp")
    p = subprocess.Popen([HERE + "/dae", "watch", "--kinds", "file", "--folder", d, "--until", "hello.txt", "--timeout", "10"], stdout=subprocess.PIPE, text=True)
    time.sleep(1); open(d + "/hello.txt", "w").write("hi"); out = p.communicate(timeout=15)[0]
    check(p.returncode == 0 and "new: " in out, "watch: sees a new file and ends", out); shutil.rmtree(d)


parts = {f.__name__: f for f in (calculator, textedit, finder, safari, errors, watching)}
if __name__ == "__main__":
    if dae("state")["code"] == 2: sys.exit("Daedalus isn't reachable")
    t = time.time()
    with concurrent.futures.ThreadPoolExecutor() as pool:
        for name, job in [(n, pool.submit(parts[n])) for n in (sys.argv[1:] or parts)]:
            try: job.result()
            except Exception as e: check(False, name, repr(e))
    print(f"{sum(results)} of {len(results)} ok in {time.time() - t:.0f} s"); sys.exit(0 if all(results) else 1)
