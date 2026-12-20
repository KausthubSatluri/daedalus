# Parallel: plan while the user talks, act when they stop, read while it works

Status: design only, plus `scripts/compare-parallel.py`. Nothing here is in the app yet. Built on `plan-ahead`.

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
- Cold start: 0.3 s for the process and 0.9 s for its first session; later sessions take about 0.01 s. The app lets the process
  exit after 60 s idle, so starting it at the wake word should save about 1.2 s on the first request.
- Not measured: screenshots in parallel, more than three at once, long runs or usage limits.

`ACPPool` in `CLIModels.swift` handles one request at a time and restarts the process when busy; it needs to match replies to
sessions, as the script does, before the app can do any of this.
