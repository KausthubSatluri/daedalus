#!/usr/bin/env python3
"""Real workflows on this Mac, once per model: did it work (checked without the model), how long, how many looks, what it cost.
Uses the mouse, so each run waits until nobody has touched the Mac for 25 s; a run the user interrupts is thrown away and done again.
Works only in Safari, TextEdit, Numbers and a folder it makes on the Desktop, and closes or deletes only what it made.
  scripts/compare-models.py results.jsonl [--models helium-low,luna] [--tasks files,form] [--reps 1] [--budget 4] [--minutes 60]
  scripts/compare-models.py results.jsonl --report
Runs already in the results file are skipped, so it can be stopped and continued. Keys come from Daedalus's settings; the user's own
model choice isn't changed (ALTITUDE_TRIAL). Screenshots of the whole screen go to the services tried, as in normal use."""
import argparse, collections, http.server, json, os, random, re, shutil, signal, statistics, subprocess, sys, threading, time, urllib.parse, urllib.request

APP, LOG = os.path.expanduser("~/Applications/Daedalus.app"), os.path.expanduser("~/Library/Logs/Altitude.log")
OR = lambda model, thinking, host: dict(provider="openrouter", model=model, thinking=thinking, host=host)
MODELS = {
    "helium-low": dict(provider="antigravity", model="gemini-helium-low"),
    "haiku-cli": dict(provider="claude-code", model="claude-haiku-5-5"),   # Claude Code CLI, low effort
    "sonnet-low": dict(provider="antigravity", model="claude-sonnet-5-5-low"),
    "deepseek-fireworks": OR("deepseek/deepseek-v4.1-flash-1214", "none", "fireworks/ultrafast"),
    "deepseek-low": OR("deepseek/deepseek-v4.1-flash-1214", "low", "fireworks/ultrafast"),
    "deepseek-own": OR("deepseek/deepseek-v4.1-flash-1214", "none", "deepseek"),
    "luna-fast": OR("openai/gpt-6-luna", "none", "openai/fast"),
    "luna": OR("openai/gpt-6-luna", "none", "openai"),
    "terra-fast": OR("openai/gpt-6.1-terra", "none", "openai/fast"),
    "helium-minimal": OR("google/gemini-helium", "minimal", "google-ai-studio"),
    "haiku": OR("anthropic/claude-haiku-5.5", "none", "anthropic"),
    "deepseek-direct": dict(provider="deepseek", model="deepseek-flash", thinking="none"),
}
FOLDER, MARK = os.path.expanduser("~/Desktop/Daedalus Trial"), ".made-by-compare-models"
SITES = ("wikipedia", "github", "ycombinator", "google.", "duckduckgo", "bing.", "127.0.0.1", "localhost")
submitted, draft = [], []
FILES = ("beach.png", "receipt-scan.png", "team-photo.jpg", "meeting-notes.txt", "report-final-v2.txt", "cover-letter.txt", "sales-q3.csv", "budget.csv")


def osa(script, *args, wait=15):
    try: r = subprocess.run(["osascript", "-", *args], input=script, capture_output=True, text=True, timeout=wait)
    except subprocess.TimeoutExpired: return None
    return r.stdout.strip() if r.returncode == 0 else None


# What was open before, so only new things are closed.
def tabs():
    o = osa('set o to ""\ntell application "Safari"\nrepeat with w in windows\nrepeat with t in tabs of w\ntry\nset o to o & (URL of t) & linefeed\nend try\nend repeat\nend repeat\nend tell\nreturn o')
    return [u for u in (o or "").splitlines() if any(s in u for s in SITES)]

def docs(app):
    o = osa(f'set o to ""\ntell application "{app}"\nrepeat with d in documents\nset o to o & (name of d) & linefeed\nend repeat\nend tell\nreturn o')
    return (o or "").splitlines()

def clean(before):
    osa('''on run argv
set old to linefeed & (item 1 of argv) & linefeed
tell application "Safari"
repeat with w in windows
repeat with i from (count tabs of w) to 1 by -1
try
set u to URL of tab i of w
if old does not contain (linefeed & u & linefeed) then
repeat with s in {''' + ", ".join(f'"{s}"' for s in SITES) + '''}
if u contains s then
close tab i of w
exit repeat
end if
end repeat
end if
end try
end repeat
end repeat
end tell
end run''', "\n".join(before["tabs"]), wait=30)
    for app in ("TextEdit", "Numbers"):
        osa(f'''on run argv
set old to linefeed & (item 1 of argv) & linefeed
tell application "{app}"
repeat with i from (count documents) to 1 by -1
if old does not contain (linefeed & (name of document i) & linefeed) then close document i saving no
end repeat
end tell
end run''', "\n".join(before[app]), wait=30)
    close_finder()
    if os.path.exists(os.path.join(FOLDER, MARK)): shutil.rmtree(FOLDER)
    for n in ("Images", "Documents", "Data", "untitled folder"):   # made on the Desktop by mistake: only if new and empty
        d = os.path.join(os.path.dirname(FOLDER), n)
        if n not in before["desktop"] and os.path.isdir(d):
            try: os.rmdir(d)
            except OSError: print(f"left on the Desktop, not empty: {n}", flush=True)

    for d in ("Desktop", "Documents", "Downloads", "Pictures", "Movies", "Music", ""):   # test files moved out of the folder: ours by name, age and size
        for n in FILES + ("Report.txt", "Report.txt.txt"):
            f = os.path.join(os.path.expanduser("~"), d, n)
            if os.path.isfile(f) and os.stat(f).st_birthtime >= before["at"] and os.path.getsize(f) <= 10:
                os.remove(f); print(f"  a test file had been moved to ~/{d}: removed {n}", flush=True)

def close_finder():
    """The test folder's windows: once it's deleted they'd turn into Desktop windows and confuse the next model."""
    osa('''tell application "Finder"
repeat with i from (count of Finder windows) to 1 by -1
try
if (POSIX path of (target of Finder window i as alias)) contains "/Daedalus Trial" then close Finder window i
end try
end repeat
end tell''')

def folder():
    if os.path.exists(FOLDER):
        if not os.path.exists(os.path.join(FOLDER, MARK)): sys.exit(f"{FOLDER} exists and isn't mine: move it first")
        shutil.rmtree(FOLDER)
    os.makedirs(FOLDER); open(os.path.join(FOLDER, MARK), "w").close()

def put(name, text):
    with open(os.path.join(FOLDER, name), "w") as f: f.write(text)

def note(name, text):
    folder(); put(name, text)
    subprocess.run(["open", "-a", "TextEdit", os.path.join(FOLDER, name)]); time.sleep(1.5)


# The workflows: set up, what to ask, and how to check it.
class Form(http.server.BaseHTTPRequestHandler):
    PAGE = """<!doctype html><meta charset=utf-8><title>Cedar Lodge booking</title><style>body{font:16px system-ui;max-width:640px;margin:30px auto}
label{display:block;margin:14px 0 4px}input,select,textarea{font:inherit;padding:6px}fieldset{margin-top:14px}button{margin:24px 0;font:inherit;padding:8px 20px}</style>
<h1>Cedar Lodge booking</h1><form method=post action=/book><label>Full name</label><input name=name size=40><label>Email</label><input name=email size=40>
<label>Arrival date</label><input type=date name=arrival><label>Nights</label><input type=number name=nights min=1 max=30>
<label>Room type</label><select name=room><option value="">Choose…</option><option>Standard</option><option>Garden view</option><option>Lake view</option><option>Family suite</option></select>
<fieldset><legend>Meals</legend><label><input type=radio name=meals value=none checked> No meals</label><label><input type=radio name=meals value=breakfast> Breakfast</label>
<label><input type=radio name=meals value=half> Half board</label></fieldset><label><input type=checkbox name=parking value=yes> I need parking</label>
<label><input type=checkbox name=newsletter value=yes checked> Send me the newsletter</label><label>Special requests</label><textarea name=requests rows=4 cols=50></textarea><br><button>Book</button></form>
<script>const f=document.forms[0],tell=()=>fetch('/draft',{method:'POST',body:new URLSearchParams(new FormData(f))});f.addEventListener('input',tell);f.addEventListener('change',tell)</script>"""
    def reply(self, text):
        b = text.encode(); self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self): self.reply(self.PAGE)
    def do_POST(self):
        (draft if self.path == "/draft" else submitted).append(dict(urllib.parse.parse_qsl(self.rfile.read(int(self.headers.get("Content-Length", 0))).decode())))
        self.reply("<!doctype html><title>Booked</title><h1>Thank you, your booking is in.</h1>")
    def log_message(self, *a): pass

def words(t): return set(re.findall(r"[a-z0-9]{3,}", t.lower()))
def get(url): return json.load(urllib.request.urlopen(url, timeout=10))

def files_setup():
    folder()
    for n in ("beach.png", "receipt-scan.png", "team-photo.jpg"): put(n, "")
    put("meeting-notes.txt", "Notes"); put("report-final-v2.txt", "Report"); put("cover-letter.txt", "Letter"); put("sales-q3.csv", "a,b\n1,2\n"); put("budget.csv", "a,b\n3,4\n")
    osa('''on run argv
tell application "Finder"
activate
set w to make new Finder window to (POSIX file (item 1 of argv) as alias)
set current view of w to icon view
set bounds of w to {500, 250, 1450, 750}
end tell
end run''', FOLDER); time.sleep(1)
def files_check(said):
    want = {"Images/beach.png", "Images/receipt-scan.png", "Images/team-photo.jpg", "Documents/meeting-notes.txt", "Documents/Report.txt", "Documents/cover-letter.txt", "Data/sales-q3.csv", "Data/budget.csv"}
    have = {os.path.relpath(os.path.join(d, f), FOLDER) for d, _, fs in os.walk(FOLDER) for f in fs if not f.startswith(".")}
    return have == want, f"{len(have & want)}/8 files in place" + ("; wrong: " + ", ".join(sorted(have - want)) if have - want else "") + (f"; {8 - len(have)} missing" if len(have) < 8 else "")

def form_setup():
    submitted.clear(); draft.clear()
    note("Trip details.txt", "Trip to Cedar Lodge\n\nGuest: Maya Lindqvist\nEmail: maya.lindqvist@example.com\nWe arrive on 14 March 2027 and leave on 18 March 2027.\n"
         "We'd like a room looking onto the lake, with breakfast.\nWe're coming by car.\nNo marketing emails please.\nPlease ask for: a cot for the baby\n")
def form_check(said):
    s = (submitted or draft or [{}])[-1]
    ok = dict(name=s.get("name", "").strip() == "Maya Lindqvist", email=s.get("email", "").strip() == "maya.lindqvist@example.com", arrival=s.get("arrival") == "2027-03-14", nights=s.get("nights") == "4",
              room=s.get("room") == "Lake view", meals=s.get("meals") == "breakfast", parking=s.get("parking") == "yes", newsletter="newsletter" not in s, requests="cot" in s.get("requests", "").lower())
    return all(ok.values()) and bool(submitted), ("" if submitted else "never submitted, ") + f"{sum(ok.values())}/9 fields" + "".join(f" {k}!" for k, v in ok.items() if not v)

SPEND = [("Train tickets", 84.50), ("Hotel", 312.00), ("Dinner with client", 67.25), ("Taxi", 23.80), ("Conference pass", 199.00), ("Printing", 14.95)]
def sheet_setup(): note("Expenses.txt", "Work trip expenses\n\n" + "\n".join(f"{n} - ${a:.2f}" for n, a in SPEND) + "\n")
def sheet_check(said):
    o = osa('set o to ""\ntell application "Numbers"\nrepeat with s in sheets of document 1\nrepeat with t in tables of s\nrepeat with v in (get value of cells of t)\ntry\nif contents of v is not missing value then set o to o & (contents of v) & linefeed\nend try\nend repeat\nend repeat\nend repeat\nend tell\nreturn o', wait=30)
    nums = []
    for l in (o or "").splitlines():
        try: nums.append(round(float(l.replace("$", "").replace(",", "")), 2))
        except ValueError: pass
    total = round(sum(a for _, a in SPEND), 2)
    n = sum(a in nums for _, a in SPEND)
    return n == 6 and total in nums and "701.5" in said, f"{n}/6 amounts, total {'in' if total in nums else 'not in'} sheet, {'said' if '701.5' in said else 'not said'}; cells: {' | '.join((o or '').splitlines())[:300]}"

def heights_check(said):
    d = osa('tell application "TextEdit" to get text of document 1') or ""
    n = ("330" in d) + ("634" in d) + bool(re.search(r"38[01]|443", d))
    return n == 3, f"{n}/3 heights"
def release_check(said):
    tag = subprocess.run(["gh", "api", "repos/ggml-org/whisper.cpp/releases/latest", "--jq", ".tag_name"], capture_output=True, text=True).stdout.strip()
    return bool(tag) and tag.lstrip("v") in said, f"newest is {tag}"
def news_check(said):
    base = "https://hacker-news.firebaseio.com/v0/"
    for i in get(base + "topstories.json")[:4]:
        story = get(f"{base}item/{i}.json"); w = words(story["title"])
        if w and len(w & words(said)) >= 0.7 * len(w): return True, "a current top story"
    return False, "not one of the top 4 stories"

NOTHING = lambda: None
TASKS = {   # seconds allowed, set-up, request, check
    "files": (240, files_setup, 'The folder "Daedalus Trial" on my Desktop is open in Finder. Make three folders in it called Images, Documents and Data. Move the pictures into Images, the text files into Documents and the CSV files into Data. '
              'Then rename report-final-v2.txt to Report.txt.', files_check),
    "form": (240, form_setup, "Book Cedar Lodge for me. My trip details are in the TextEdit note that's open. In Safari, go to http://127.0.0.1:PORT, fill in the booking form from the note, and press Book. You have my permission to submit it.", form_check),
    "sheet": (240, sheet_setup, "My expenses are in the TextEdit note that's open. Make a new blank Numbers spreadsheet with the item and amount of each one in its own row, and the total under them. Tell me the total. Leave the spreadsheet open and don't save it.", sheet_check),
    "heights": (240, NOTHING, "Use Safari for this. Look up on Wikipedia how tall the Eiffel Tower, the Tokyo Skytree and the Empire State Building are, in meters. Write the three names and heights in a new TextEdit document, one per line. "
                "Then close the Safari tabs you opened, and leave the document open.", heights_check),
    "release": (150, NOTHING, "Use Safari for this. Find the whisper.cpp project on GitHub, open its Releases page, and tell me the newest version number and one thing that changed in it. Then close the Safari tab you opened.", release_check),
    "news": (150, NOTHING, "Use Safari for this. Go to Hacker News, open the comments of the top story, and tell me the story's title and what the first comment says. Then close the Safari tabs you opened.", news_check),
}


def idle():
    o = subprocess.run("ioreg -c IOHIDSystem | awk '/HIDIdleTime/ {print $NF/1000000000; exit}'", shell=True, capture_output=True, text=True).stdout
    return float(o or 0)

def locked(): return '"CGSSessionScreenIsLocked"=Yes' in subprocess.run(["ioreg", "-n", "Root", "-d1"], capture_output=True, text=True).stdout

def quit_app():
    osa('tell application id "dev.altitude.Altitude" to quit')
    for _ in range(50):
        if subprocess.run(["pgrep", "-x", "Daedalus"], capture_output=True).returncode: return
        time.sleep(0.1)

END = re.compile(r"^([\d.]+) (done\(|confirm\(|error\(|status\(\"Stopped|working\(false\))", re.M)   # working(false) alone: it stopped to ask something

def run(model, task):
    cap, setup, request, check = TASKS[task]
    request = request.replace("PORT", str(Form.port))
    quit_app()
    before = dict(at=time.time() - 1, tabs=tabs(), TextEdit=docs("TextEdit"), Numbers=docs("Numbers"), desktop=os.listdir(os.path.dirname(FOLDER)))
    try:
        setup()
        start = os.path.getsize(LOG)
        def new():
            with open(LOG, errors="ignore") as f: f.seek(start); return f.read()
        subprocess.run(["open", "-n", "--env", "ALTITUDE_TRIAL=" + json.dumps(MODELS[model]), *(["--env", "ALTITUDE_RAW=" + os.environ["ALTITUDE_RAW"]] if "ALTITUDE_RAW" in os.environ else []), APP, "--args", "--run", request], check=True)
        t0 = time.time()
        looped = False
        while time.time() - t0 < cap and not END.search(new()) and not looped:
            time.sleep(0.5); steps = re.findall(r'step\("(seen: .*)', new()); looped = len(steps) >= 8 and len(set(steps[-8:])) == 1   # the same thing eight times running
        time.sleep(1); log = new(); ended = time.time()
        end = END.search(log); began = re.search(r"^([\d.]+) working\(true\)", log, re.M)
        said = "\n".join(l for l in log.splitlines() if re.match(r"[\d.]+ (say|done)\(", l))
        quit_app()
        try: ok, why = check(said)
        except Exception as e: ok, why = False, f"check failed: {e}"
        usage = [(int(i), int(o), int(c), float(f)) for i, o, c, f in re.findall(r"usage\(.*?input: (\d+), output: (\d+), cached: (\d+), firstTokenSeconds: Optional\(([\d.]+)\)", log)]
        problem = re.search(r"^[\d.]+ error\((.*)", log, re.M)
        return dict(model=model, task=task, ok=bool(ok), why=why, end=("asked" if end.group(2).startswith("working") else end.group(2).strip('("')) if end else "looped" if looped else "timeout", secs=round(float(end.group(1)) - float(began.group(1)), 1) if end and began else None,
                    looks=len(usage), first=round(statistics.median(u[3] for u in usage), 2) if usage else None, tokens_in=sum(u[0] for u in usage), tokens_out=sum(u[1] for u in usage),
                    cost=round(sum(float(c) for c in re.findall(r"cost: Optional\(([\d.e-]+)\)", log)), 5), used=(re.findall(r"\| model: ([^\"]+)\"", log) or [None])[-1],
                    touched="Resuming" in log, error=problem.group(1)[:300] if problem else None, at=round(ended)), log
    finally:
        quit_app(); clean(before)


def report(rows):
    by = collections.defaultdict(list)
    for r in rows: by[r["model"]].append(r)
    tasks = [t for t in TASKS if any(r["task"] == t for r in rows)]
    print("| Model | Worked | Median secs (when it worked) | Looks per task | First word | Cost per task | " + " | ".join(tasks) + " |\n" + "|---" * (6 + len(tasks)) + "|")
    med = lambda v: f"{statistics.median(v):.1f}" if v else "-"
    for m, rs in sorted(by.items(), key=lambda x: -sum(r["ok"] for r in x[1]) / len(x[1])):
        cells = ["; ".join(("yes" if r["ok"] else "NO") + f" {r['secs'] or r['end']}" + ("" if r["ok"] else f" ({r['why']})") for r in rs if r["task"] == t) for t in tasks]
        print(f"| {m} | {sum(r['ok'] for r in rs)}/{len(rs)} | {med([r['secs'] for r in rs if r['ok'] and r['secs']])} | {med([r['looks'] for r in rs])} | {med([r['first'] for r in rs if r['first']])} | ${statistics.mean(r['cost'] for r in rs):.4f} | " + " | ".join(cells) + " |")


def main():
    signal.signal(signal.SIGTERM, lambda *_: sys.exit("stopped")); signal.signal(signal.SIGINT, lambda *_: sys.exit("stopped"))   # clean up first
    p = argparse.ArgumentParser(); p.add_argument("out"); p.add_argument("--models", default=",".join(MODELS)); p.add_argument("--tasks", default=",".join(TASKS))
    p.add_argument("--reps", type=int, default=1); p.add_argument("--budget", type=float, default=4); p.add_argument("--minutes", type=float, default=60); p.add_argument("--report", action="store_true")
    a = p.parse_args()
    rows = [json.loads(l) for l in open(a.out)] if os.path.exists(a.out) else []
    if a.report: return report(rows)
    models, tasks = a.models.split(","), a.tasks.split(",")
    if set(models) - set(MODELS) or set(tasks) - set(TASKS): sys.exit("unknown model or task")
    was_running = subprocess.run(["pgrep", "-x", "Daedalus"], capture_output=True).returncode == 0
    numbers_open = subprocess.run(["pgrep", "-x", "Numbers"], capture_output=True).returncode == 0
    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Form); Form.port = server.server_address[1]   # any free one
    threading.Thread(target=server.serve_forever, daemon=True).start()
    awake = subprocess.Popen(["caffeinate", "-dis", "-w", str(os.getpid())])
    stop, last, broken, busy = time.time() + a.minutes * 60, None, set(), collections.Counter()
    try:
        for rep in range(a.reps):
            for task in tasks:
                for model in random.sample(models, len(models)):   # a different order each time, so no model always goes first
                    while sum(r["model"] == model and r["task"] == task for r in rows) <= rep and model not in broken:
                        spent = sum(r["cost"] for r in rows)
                        if spent >= a.budget: print(f"stopped: ${spent:.2f} spent"); return
                        while locked() or not (idle() >= 25 or (last and idle() >= time.time() - last - 1)):   # nobody at the Mac, or untouched since the last run
                            if time.time() > stop: print("stopped: time is up, waiting for the Mac to be free"); return
                            time.sleep(1)
                        if time.time() > stop: print("stopped: time is up"); return
                        row, log = run(model, task)
                        with open(a.out + ".log", "a") as f: f.write(f"== {json.dumps(row)}\n{log}\n")
                        if row["touched"]: last = None; print(f"{model} {task}: you used the Mac, doing it again later", flush=True); continue
                        last = time.time()
                        if row["error"] and "HTTP 429" in row["error"] and busy[model] < 4:   # the service was full: says nothing about the model
                            busy[model] += 1; print(f"{model} {task}: rate-limited, trying again in a minute", flush=True); time.sleep(60); continue
                        if row["error"] and not row["looks"]: broken.add(model); print(f"{model}: can't be used: {row['error']}", flush=True); continue
                        rows.append(row)
                        with open(a.out, "a") as f: f.write(json.dumps(row) + "\n")
                        print(f"{model:19} {task:8} {'worked' if row['ok'] else 'FAILED':6} {row['secs'] or row['end']} s, {row['looks']} looks, ${row['cost']:.4f}, {row['why']}", flush=True)
    finally:
        server.shutdown(); awake.terminate()
        if not numbers_open and not docs("Numbers"): osa('tell application "Numbers" to quit')
        if was_running: subprocess.run(["open", "-n", APP])
        report(rows)

main()
