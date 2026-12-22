# Speed: what was done, what was learned, what is left

Goal: real tasks in 20% of the time they took, without giving up a right answer. State on 2026-12-22, over 31 real tasks, typed: 21.8 s to
6.5 s the first time (-70%), about 4 s when a remembered way is taken (-77%). Most tasks were timed once or twice, so single numbers are
rough. A real spoken clean-up session showed much less gain: it was mostly one-step requests, still about 3 s each.

## The three layers
1. **No model**: the wording is recognised and there is one right way (0-2 s). `SystemCommand`, `QuickCommand`, `Routes`.
2. **The model decides, code does the work**: it writes a whole document, or names the pages to read, once. Most of the gain came from here.
3. **The model all the way**: new, visual or ambiguous. The slow part, most of real use, and the next thing to work on.

## Where the time goes in layer 3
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
- `Agent.prepare`: the first plan is asked for during the pause that ends a spoken sentence. The final words were known 0.64 s early (median) in 74%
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

## Ideas for layer 3, by expected gain
Estimates are guesses until measured.
1. **Prepare with the picture.** Most real requests point at the screen ("close this", "click the second one"), so nothing is prepared for them. Take the
   screenshot when the sentence sounds finished, ask with it, and use the answer only if the words and the screen are still the same. Up to 0.6-1.5 s off
   every spoken request, also the one-step ones that gained nothing so far.
2. **Bigger plans.** 35-46% of replies do one thing and look again. Go through those pairs in the logs: how often could the second action have been named already?
   Then change the rule or the examples in the prompt, or let code continue when the next step is certain.
3. **Confirm without the model.** 23-30% of replies have no action, and some only confirm. Where code can check the result (window gone, text there, page opened), finish without that look.
4. **Overlap.** Ask for the next step from the first picture after the actions, while the screen settles; drop the answer if the screen changed in a way that matters. Costs quota.
5. **Tails.** Ask twice earlier than 2.6 s, or at once for first steps. Measure what it costs in quota.
6. **Fixed sleeps.** 20-odd in `Agent.swift` (0.1-1.5 s), and `quit` waits 6 s for an app that is showing a save dialog. Replace them with conditions.
7. **Input size.** Every request is 15-20k tokens; about 11.7k are the Antigravity CLI's own and can't be removed. Ours is the prompt (about 14k characters), the element list and
   the history. The real session's first word came 0.5 s later than in the tests: find out why (picture, history, list length, or the hour).
8. **Settling**: 0.4 s median, 1.0-1.1 s for 1 in 10. Only the slow tail is worth work.
9. **"Close <app>"** for every app name is still often a model request (3 s instead of 0.2 s).

Weak tasks to use as tests: Chess (13-21 s), research over several web pages (9-16 s), Apple Maps (7-9 s), usage of two services in one request (14.5 s).
