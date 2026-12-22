# Parallel: plan while the user talks, act when they stop, read while it works

Status: the shared connection and the early start are built (`Sources/AltitudeCore/Antigravity.swift`). The app still asks one thing
at a time: steps 1-4 below come next. Built on `plan-ahead`.

## Goal
Fewer stops for a model decision, and no idle waiting at the ones that remain. A step with a screenshot waits about 2-5 s for
the model's first word; the rest of the answer follows in under half a second, so a long plan costs about the same as one click.

## Roles
- **Planner** (model): writes a whole plan; may prepare the next one while the current one runs.
- **Hands** (the Mac, no model): the only one that touches the screen. Runs the plan, checks every step, collects pages.
- **Readers** (model, several at once): each takes captured pages (text and screenshot) and returns the facts asked for.

## When a step may go in a plan
1. Known: its target can be named without seeing the next screen.
2. Checkable: the Mac can tell by itself that it worked.
3. Safe to get wrong. Send, delete, buy and submit always end the plan.

Independence (a failed page doesn't stop the others) is a bonus. The plan ends at the first step that fails 1-3.
Surprises are handled by a few fixed rules (decline a popup, wait for a slow page, stop if a button is missing), not by
branches the model writes. A failure keeps what was already collected and asks only about the broken part.
Only tabs the agent opened are closed, and only after a successful capture.

## Order of work
1. Plan on partial speech. Nothing is done on screen until the user stops, except harmless moves. Drop the plan if the words change.
2. Collect step: open several pages together, then capture and close each.
3. Prepare the next plan while acting; use it only if the screen matches what it expected.
4. Several readers, with their facts put into a template from the plan.

## Measured (2026-12-20, gemini-helium-low through Antigravity, made-up pages, text only, sessions already open)
| Requests | Until all were done |
|---|---|
| 1 page, 1 request | 1.7, 1.6 s |
| 3 pages, 3 requests at once, one process | 1.8, 1.6 s |
| 3 pages, 3 requests at once, three processes | 1.5 s |
| 3 pages in 1 request | 1.7, 1.8 s |

- All answers were right. Three at once are not queued, and one `agy acp` process is enough (one session per request).
- For three short pages, one joined request is as fast as three readers. Readers matter for overlap, long pages or many pages.
- Cold start: 0.3 s for the process and 0.9 s for its first session; later sessions take about 0.01 s.
- Not measured: more than three at once, long runs or usage limits.

## Built: one connection, many requests
`Antigravity` keeps one `agy acp` process and gives every request its own session; a task's next step goes back to its own. Stopping
or failing one request leaves the others alone. `CLIModel.warm` starts the process when Daedalus opens or hears its name, and
again at the first words if it has exited (since 2026-12-21 after 10 minutes idle, before that 60 s). Background talk can therefore keep the process running while
Daedalus is open and listening, but nothing is sent to the model.

Measured in the same way with a screenshot (`altitude-tests cli-parallel <shot.jpg>`): first reply 3.14, 2.94, 2.99 s cold and
1.69, 2.21, 2.05 s warmed; three at once, all done in 2.54 and 2.53 s.

## Waiting before a look (measured 2026-12-20)
The old rule: after actions, `Agent.step` captured the screen until two small captures match on every pixel (at most 10). Over 583 looks in the
log, the gap from the last action to the next look had a median of 1.8 s; 31% were over 2.4 s.
Recorded with `altitude-tests settle` (eight pages, one load each, Safari, fast connection; rules replayed on the recordings):

| Page | Looks final at | Current rule looks at | Ignoring the menu bar and changes under 0.5% |
|---|---|---|---|
| example.com | 0.4 s | 1.3 s | 0.6 s |
| Hacker News | 0.3 s | 0.9 s | 0.6 s |
| Wikipedia, Skytree | 0.9 s | 1.7 s | 1.1 s |
| Hacker News, new | 0.2 s | 1.1 s | 0.3 s |
| Wikipedia, Eiffel | 1.7 s (readable from 0.9 s; then a banner moves everything) | 0.6 s: still the old page | 0.3 s: still the old page |
| GitHub releases | 2.4 s | 0.3 s: still the old page | 0.3 s: still the old page |
| apple.com | 1.5 s (readable from 0.8 s) | 1.1 s | 1.1 s |
| DuckDuckGo | 2.7 s | 1.1 s: blank, no results | 0.3 s: still the old page |

- Menu bar icons alone break the exact match: on a still screen about 6 in 10 captures differed from the one before.
- A still picture doesn't mean loaded: the old page stays up until the new one arrives.

The rule now (`Settle.swift`; `ALTITUDE_SETTLE=0` gives the old one): ignore the menu bar and changes under 0.3%, and wait while the
browser says it's loading. Safari: its Stop/Reload button. Zen: the page's `AXLoadingProgress` (0.5 at once on the old page, 0, then 1);
Zen doesn't expose the button. Chrome should work by either but wasn't tried. Limits: 1.2 s still after the new page shows, 5 s in all.
After Return or a click in a browser, a still screen isn't believed until loading began, the address changed, or 1.2/0.8 s passed: Safari
took 0.65 and 0.73 s to begin loading from a new tab, and one look came before that.

- Safari, 5 pages with the final rule: all fully loaded at the look (0.9-2.9 s). Zen, 2 pages, before the Return/click rule: both right.
- Real tasks (`SWITCH=ALTITUDE_SETTLE scripts/compare-hard.sh`), final rule: release 11.2 and 9.5 s, news 12.7 s; old rule in the same session
  24.3, 16.9 and 19.1 s, but most of that gap was slow replies and missteps. The wait itself averaged 1.1 s against 1.7 s.
- `--page-watch` and `--settle-test` (see `AltitudeApp.swift`) check another browser. Never start a second copy of Zen to test: it runs its updater.

## Web apps, waits and typing (2026-12-20, after a real session)
- A web app (Google Maps) changes its address at once and fetches the rest without saying so: an address change alone now also needs the
  picture to have changed and stayed still for 0.5 s.
- A `wait` at the end of a reply is the longest to wait, not a sleep: it ends once something changed and stayed still.
- Directions and searches open by address instead of filling in the page. Text typed right after cmd+t lost its first letters: 0.35 s rest.
- One run each, before -> after: Apple Maps drive time 31.8 -> 11.5 and 11.0 s; Maps search then Directions 53.8 -> 24.4 s. Google directions with
  and without tolls: before 37.1 and 21.9 s, after 21.8 and 24.4 s, so no clear gain there. The waits after opening a map mostly ran their
  full 2-3 s, so there may be more to take out.
- The note beside the orb (`PhaseClock`) shows each screenshot and what the time goes to; the log gets a `time:` line per task.

## Hearing (`Hearing.swift`)
Silence after the words makes no difference to Parakeet (`altitude-tests trail`: 38-39 of 54 right at 0.1-1.2 s), but the same words are heard
differently from pass to pass (12 of 54), and most misses are names. So the last draft goes to the model when it differs from the final
text, with apps the words sound like. Turns end later after a trailing word or a long sentence, judged on a draft made after the last word.

## Where the time goes (second real session, 2026-12-20)
45 s of model tasks: thinking 33.8 s, settling 7.7 s. First word: median 2.35 s before the speech notes, 2.42 s after, so they cost nothing
noticeable; the number of trips does (about 2.5 s each). Three 2 s settles came from treating an address that wasn't read before the action as
a new page (`Settle.arrived`); shortcuts in a browser now settle in 0.4-0.7 s.

One speech model for requests: Parakeet loads when the name is heard (0.8 s), and words finished before then wait for it (`ParakeetLoad`);
Whisper only hears the name, or steps in if it can't load. Keeping it loaded while asleep took about 1.5 GB more (footprint 406 MB -> 1.8-2.0 GB).

### Sentences cut off mid-way
A turn ended after 0.8 s below a loudness threshold, and the threshold's noise floor rose with every soft word, so the softer end of a sentence was
"silence". Log sign: the next piece finishes about 1 s after the one before, so it was spoken during the "pause". `altitude-tests turns` (24 made-up
sentences, the second half softer in two of three): 12-13 lost words before, 0 after. Now the pause is measured from the last word Parakeet hears
(`stillTalking`, `wordsOver`), the floor can't rise during a turn, and a final pass that hears nothing falls back on the draft. Measured alone, a
request goes out 0.93 s after the last word (0.55 s before, when soft endings already counted as the pause).

## Is it noise? (the user's own recordings, 10 sentences in each setting, 2026-12-20)
| | Sentences right, through Daedalus's whole listening path | Words wrong | The other sound by itself |
|---|---|---|---|
| Quiet room | 10 of 10 | 0 of 76 | -66 dB |
| Music | 9 of 10 | 1 of 76 | -54 dB |
| Someone talking | 3 of 10 (2 ignored completely, 1 was the other person's words) | 20 of 76 | -45 dB |

The user's voice was about -33 dB. The talking was also 9 dB louder than the music, so part of the gap is loudness.
- macOS's own isolation (`AUSoundIsolation`, `voice-set-apple`) removes the room and music, not the other voice (-45 -> -46 dB): 0 to 3 of 10 right. It keeps
  voices, any voice.
- With the recorded talking mixed into the quiet set (`voice-set-mix`), words wrong: 76 as loud as it was, 38 at 6 dB less, 16 at 20 dB less, 3 at 30 dB less.
  So a filter for one person's voice would have to take out 20-30 dB of the other one without hurting the user's.
- The sentences were read aloud, so spontaneous speech in a quiet room may do worse than this.
