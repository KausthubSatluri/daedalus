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
again at the first words if it has exited after 60 s idle. Background talk can therefore keep the process running while
Daedalus is open and listening, but nothing is sent to the model.

Measured in the same way with a screenshot (`altitude-tests cli-parallel <shot.jpg>`): first reply 3.14, 2.94, 2.99 s cold and
1.69, 2.21, 2.05 s warmed; three at once, all done in 2.54 and 2.53 s.

## Waiting before a look (measured 2026-12-20, nothing changed yet)
After actions, `Agent.step` captures the screen until two small captures match on every pixel (at most 10). Over 583 looks in the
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
- A still picture doesn't mean loaded: the old page stays up until the new one arrives. Ignoring small changes by itself would make
  early looks more common, so it needs a "still loading" signal from the browser as well (not tried yet; Safari, then Zen).
