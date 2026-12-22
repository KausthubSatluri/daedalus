# Speed: what was done, what was learned, what is left

Goal: real tasks in 20% of the time they took, without giving up a right answer. State on 2026-12-22, over 31 real tasks, typed: 21.8 s to
6.5 s the first time (-70%), about 4 s when a remembered way is taken (-77%). Most tasks were timed once or twice, so single numbers are
rough. A real spoken clean-up session showed much less gain: it was mostly one-step requests, still about 3 s each.

## Round two (2026-12-22): requests the model handles all the way
Requests about what's on screen, on real apps and pages, each result checked on screen.

| | Before | After |
|---|---|---|
| Spoken, 13 requests used while tuning (1-2 runs each) | 4.0 s | 1.5 s (-61%) |
| Spoken, 8 requests never tuned for (one run each) | 4.3 s | 1.4 s (-67%) |
| Typed, 11 requests used while tuning (about 3 runs each) | 4.0 s | 2.4 s (-40%) |
| Typed, 24 requests never tuned for (mostly one run each) | 7.7 s | 4.6 s (-39%) |

Spoken times count from the moment the turn is over, about 0.9 s after the last word (1.3 s after a long sentence). Spoken with a computer voice; typed requests get no head start.
Not better: a page's "next" button far down (4.4 to 5.5 s, but before it only claimed to have pressed it), a table on a heavy page (6.2 to 7.1 s), directions in Maps (9.2 to 8.4 s).

What did it, largest first:
1. **The window as text, not a picture** (`Sight`). A picture adds 0.5 s to the wait for the first word, whatever its size; the length of the text doesn't matter (12k or 18k tokens:
   the same). So a step gets the front window's controls and words, and the model answers `{"look":true}` when it needs to see (a color, a drawing, an app that tells macOS nothing).
   After that the task keeps getting pictures. Requests with words like "color" or "circle" get the picture at once. First word: 2.0 s before (1 in 10 over 2.7), 1.3 s now (1.7).
2. **The head start for everything** (`Agent.prepare`, `Listener.onPause`). The first plan is asked for 0.2-0.3 s into a pause, with the window (or the screenshot) as it is then, about
   0.6-0.9 s before the turn is over. Used only when the finished words and the window are the same; press targets are still checked on screen before the click.
3. **Done in the same reply.** Said as the last line of every request: name every action to the end, and set done when they complete it, since each one is checked. The same words
   higher up in the prompt changed little. Opening a settings sheet went from two or three looks to one.
4. **Local checks instead of a look**: a click counts once something on screen changed (0.02% of the picture, up to 1.2 s); a double-click on a listed item, a thumbnail in Mission Control.
5. **Waits that end when the thing is there**: the window's own text tells when it has settled (0.3-0.8 s with the next step's reading in it), typing starts when the clicked field has the
   keyboard, a wrong guess in `next`/`expect` ends once the window has been still for 1.3 s instead of after 4 s, an app asking about unsaved work is noticed after 0.4 s instead of 6.
6. **Straight to named words**: `AXScrollToVisible` on the element instead of a screenful at a time (3.0 to 1.6 s, 2.3 to 1.0 s).

Wrong before, found by checking the outcome: a link over two lines was clicked in the empty middle of its box; Calculator took only the first digit of each chunk typed; a row was pressed
instead of the link in it; menu items beyond the window's edge weren't seen, and clicking one brought the window behind it forward. All four were reported as done. "Sort these" was remembered as
a fixed way and would have been repeated blindly in another window: requests that point at the screen aren't remembered any more. Read as text, a window didn't say which option is chosen or how
long a list is (the default resolution was given as the one in use, 16 files counted for 18): the text now says "on", "selected" and the number of rows, or the model asks for the picture.

Tried, without gain: replacing the CLI's own 5k tokens of system prompt (1.15 s against 1.13), a much shorter prompt of ours with the picture (1.63 against 1.62).
Asking for the next step while the window still settles: 5.2 s against 4.8 on a settings page, whose content keeps arriving, so the early question was thrown away. Taken out.
Left alone: ending a turn sooner. The reply isn't there before the turn is over anyway.

`ALTITUDE_WORDS=0` gives pictures at every step again, for comparing.

## The three layers
1. **No model**: the wording is recognised and there is one right way (0-2 s). `SystemCommand`, `QuickCommand`, `Routes`.
2. **The model decides, code does the work**: it writes a whole document, or names the pages to read, once. Most of the gain came from here.
3. **The model all the way**: new, visual or ambiguous. The slow part, most of real use, and the next thing to work on.

## Where the time went in layer 3 (before round two)
Each step: screenshot and element list, wait for the model's first word, the rest of its reply, actions, settling.

| | 467 test steps | 39 steps of a real session |
|---|---|---|
| Wait for the first word (median, 1 in 10 over) | 1.5 s, 2.5 s | 2.0 s, 2.8 s |
| Share of step time: first word / writing / actions / settling | 50 / 8 / 13 / 5% | 61 / 2 / 13 / 7% |
| Replies with exactly one action | 35% | 46% |
| Replies with no action (an answer, or only confirming) | 30% | 23% |

The shares don't add up to 100: the rest is fixed sleeps, captures and waiting for apps, and hasn't been taken apart yet.

So: fewer looks first, then an earlier start, then shorter waits. Faster settling or faster typing alone can't give more than a few percent.

## What was built
**Fewer looks**
- `{"read":[...]}` (`WebReader`): up to 12 pages and PDFs at once in hidden browser views, 1-2 s together; starts while the reply is still being written.
- `{"read":"screen"}`: the window's words through Accessibility, scrolled-out parts too, once loaded; `"screen | words"` waits for one of them.
- `{"new":[app, text | rows | slides, title]}` (`NewDocument`, `OfficeFiles`): a finished document, table or deck in one action.
- `Routes`: a way that worked is kept on this Mac (routes.json). The same request takes it without the model; a similar one gets it as a hint.
- Plan-ahead (`menu`, `next`, `expect`) existed before; `docs/parallel.md` has its rules.

**Earlier start**
- (Round one; see round two for how it works now.) `Agent.prepare`: the first plan is asked for during the pause that ends a spoken sentence. The final words were known 0.64 s early (median) in 74%
  of 317 real requests. Only for requests that don't point at the screen (`needsNoScreen`), so it helped 2 of 24 in the real session.
- The model's process is warm from launch and stays 10 minutes (it cost 1.2 s per cold start).

**Shorter waits**
- "The first thing you write is {": no thinking before a reply (240 tokens to about 70). After something failed it may think.
- Fewer reply fields. No screenshot when the request or the last step makes it pointless (0.5 s).
- A fresh conversation per step: continuing one took 2.2 s to begin on average, 1 in 10 over 3.8; a new one 1.7 and 2.4.
- A reply that hasn't begun after 2.6 s is asked for twice (`hedgeAfter`); the first to begin wins.
- Scrolls go exactly as far as asked (a scroll smoother had tripled them), or to named words.

## Tried, without gain
- Another Gemini model (Hydrogen low): the same speed. Smaller or more compressed screenshots: no clear difference.
- Reading a search's two best results along with it: no fewer looks, 2 s slower.
- Leaving out the element list where its positions look wrong (Chess): slower.

## Lessons
- **Check the outcome, not the words "done".** Fast versions claimed a chess move that never happened, folders with the wrong name, a window that wasn't open yet.
  Look at the file, the board, the page. Drags, clicks on unknown spots and new Finder names are now checked before "done".
- **A wrong answer in 3 s is a regression.** Without thinking it confused bought and spent, and counted lines wrongly: say what numbers mean, let commands count.
- **Typed tests hide voice problems.** Spoken requests carry a `[speech note: ...]`, which kept `Routes` from ever matching for the user. Test with the note, and with `--hear`.
- **Old information looks right.** An app's usage page showed numbers an hour old. Prefer a source that is always current.
- **Baselines**: same starting screen, right version installed, tabs from the last run closed. Each of these went wrong once.
- **Rules that act without the model must be narrow**: unclear goes to the model, slower rather than wrong. The guard against misheard words also blocked "And Dictionary".
- **Tasks nobody tuned for are the honest test**: six gave -78%, and showed a fault (storage was read while still being worked out).
- Never work around a block: Screen Time limits, human checks and macOS permission pop-ups are told to the user.

## Ideas, by expected gain
1. **The first word is the floor now**: 1.1-1.4 s, over half of a one-look request. Nothing on this Mac shortens it; only a faster model or connection would.
2. **Closing many tabs**: still one look per tab (17 looks for one real request). Code could go through the tabs and close those with the words in their title, but going through them
   also loads the sleeping ones.
3. **Several things with one name** ("Show Detail" twice, a language twice) still cost a look. The model could name what it's next to.
4. **Apple Maps** and other apps that say little about their lists: 10-24 s, several looks.
5. **A picture and the text at once** for requests that may need either: no second round, twice the quota. Now the text goes first, and about one in ten asks for the picture.
6. **Pages read aloud from the window** (`{"read":"screen"}`): 0.3-1.5 s of waiting for the page plus a second look. A first answer from the part already loaded could go out sooner.

Weak tasks to use as tests: Chess (13-21 s), research over several web pages (9-16 s), Apple Maps (7-9 s), usage of two services in one request (14.5 s).
