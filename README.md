> **Daedalus** is a fork of [Altitude](https://github.com/carbongotfound/altitude): say "Daedalus" to wake it and "dismissed" to send it away. Below is Altitude's own README.

# Altitude

```sh
brew tap carbongotfound/tap && brew trust --cask carbongotfound/tap/altitude && brew install --cask carbongotfound/tap/altitude
```

Altitude is an open-source, local-first computer-use assistant for macOS. Press **⌥Space**, say or type what you
want ("make the title bold", "where do I turn on dark mode?"), and Altitude sees your screen, moves its own cursor,
clicks, types, and draws arrows and checklists over your apps. It is a native, double-clickable Mac app with its own
window, icon and menus.

[![Altitude fills in an expense form from a receipt: merchant, date, amount, category, then submits it](docs/media/altitude-demo.gif)](docs/media/altitude-demo.mp4)

<sub>**[Watch the 3-minute demo](docs/media/altitude-demo.mp4)**: it fills a form from a receipt, replies to an email,
finds a setting, compares two product pages, tidies a folder, arranges windows and pulls facts from an article. These are
real, unedited runs with the Claude Code CLI (haiku) in real time. The spoken requests use a synthetic voice. The GIF
above is the first clip at 2× speed.</sub>

It works with any model:
- **Your coding-agent subscription:** the Claude Code CLI (the default) or the Codex CLI. No API key needed.
- **Local:** Ollama, LM Studio, llama.cpp or MLX.
- **Hosted:** any OpenAI-compatible API, Anthropic, Google Gemini, OpenRouter or Groq.

Speech recognition (Whisper) and the optional spoken replies (Kokoro) run on your Mac.

Licensed under Apache-2.0. This is an independent project and is not affiliated with OpenAI.

## Requirements

- macOS 14 Sonoma or later. Universal binary: Apple silicon and Intel.
- About 150 MB of RAM idle. With voice in and out loaded: about 800 MB with the Small speech model (the pick for 8 GB
  Macs), about 1.1 GB with Large v3 Turbo. It runs on an 8 GB MacBook Air.
- A model. The default is the [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) (`claude`, signed in).

## Install

1. Download `Altitude.dmg` from [Releases](https://github.com/carbongotfound/altitude/releases/latest).
2. Open it and drag **Altitude** into **Applications**.
3. Open Altitude from Applications.

Or with [Homebrew](https://brew.sh), using the command at the top of this page. Homebrew 7 and later loads casks from
other taps only after `brew trust`; on older versions, leave that step out. Update with `brew upgrade --cask altitude`.
The first-launch step below still applies.

### "Apple could not verify Altitude" (first launch only)

Altitude is free and open source, and it isn't notarized by Apple (that needs a paid developer account), so macOS
blocks the first launch. Allow it once in System Settings:

1. Open Altitude. When macOS says it can't verify it, click **Done** (not Move to Trash).
2. Open **System Settings › Privacy & Security**.
3. Scroll down to **Security**. Next to "Altitude was blocked to protect your Mac", click **Open Anyway**.
4. Enter your password or use Touch ID, then click **Open Anyway** again.

macOS remembers this, so you only do it once. **Open Anyway** shows up for about an hour after the blocked launch.
If you don't see it, open Altitude again and go back to step 2.

On macOS 14 you can also right-click Altitude in Applications, choose **Open**, then **Open**. (macOS 15 and later
removed that shortcut.)

If you're comfortable with Terminal, this does the same thing:

```sh
xattr -dr com.apple.quarantine /Applications/Altitude.app
```

You can also [build it yourself](#build-from-source), and then macOS doesn't block it at all.

On first launch, a setup sheet asks for:

| Permission | Why | Required |
|---|---|---|
| Screen Recording | to see the screen | yes |
| Accessibility | to click and type | yes, for acting (without it Altitude shows where it would click) |
| Microphone | to talk to it | optional |

**Allow** opens the right System Settings pane, with a small panel beside it holding an Altitude tile. Drag the tile
into the list, or switch Altitude on if it is already listed. macOS only applies Screen Recording after a relaunch:
when System Settings quits Altitude for that, Altitude reopens by itself.

**Switched on but Altitude still doesn't see it?** macOS remembers the switch for one exact signature, so a copy
signed differently (for example an old build) no longer matches. Click **On but not detected? Reset and reopen** in
that panel, or run this, quit and reopen Altitude, and allow it again:

```sh
tccutil reset All dev.altitude.Altitude
```

Releases and local builds share one signature, so updates keep your permissions.

### Voice

When you open Altitude with the shortcut, it starts listening; **click the pill to type instead**. Turn that off in
Settings › General › "Listen when Altitude opens". What you say shows up under the pill **as you talk**, but nothing
happens until you've finished: Altitude waits for a clear pause (about 1.6 s, longer if your words trail off with "and",
"um" or a comma), or press **Return** or the **↑** button next to the transcript to send right away. Short pauses,
filler words and corrections ("open Calculator, no wait, TextEdit") stay in the same request. **Esc** while you talk
throws the request away. The words it acts on come from a second, careful pass over your whole recording, with
punctuation.

Speech recognition is Whisper, running on your Mac (on the GPU on Apple silicon). Pick the model in **Settings › Voice**:

| Model | Size | Notes |
|---|---|---|
| Base (English) | 57 MB | Built in, works offline from the first launch |
| Small (English) | 181 MB | Recommended for 8 GB Macs, the plain M1 and Intel Macs with 16 GB |
| Medium (English) | 514 MB | More accurate, slower on older Macs |
| Large v3 Turbo | 547 MB | Recommended for Apple silicon (M2 or newer, or any Pro/Max/Ultra) with 16 GB or more |
| Large v3 | 1,031 MB | Most accurate, slowest |

The **Recommended** tag is chosen from your Mac's chip and memory, and that's the default. Models download when you pick
them, or the first time you talk, with a progress bar in Settings; until then Altitude listens with the best model it
already has. On an M4, the final pass over a 3–15 second request takes about 0.3–0.5 s (Small) or 1 s (Turbo).

**Altitude talks back.** Replies are spoken aloud by Kokoro, also on your Mac. It's on by default; turn it off with
**Speak replies aloud** in Settings › Voice, where you also pick one of 28 voices (American and British, female and male)
and the speed. The voice (130 MB) downloads the first time it's needed; until then replies are only shown.

## Use

| Action | How |
|---|---|
| Open or close Altitude | **⌥Space** (change it in Settings), the Dock icon, or the button in the main window |
| Talk | just start speaking: Altitude listens as soon as it opens, and acts when you pause or press **Return** |
| Cancel what you're saying | **Esc** while you talk |
| Type a request | click the status pill (or the orb), or **⌘L** |
| Switch between voice and typing | **⌘D** |
| Steer | send a new instruction while it works |
| Stop the task | the **Stop** button, or **Esc Esc** |
| Take over | move your mouse or type; Altitude waits until you stop |
| Move the overlay | drag the orb to the left or right top corner |
| Remove a drawing | hover over it and click its **×** |

The pill shows a short title for the current task ("Mow the lawn"-style) for as long as it runs, also while you type
to it; replies appear under it as dark capsules and stay a few seconds. Things to try beyond clicking and typing:

- **Arrange windows:** "Safari on the left half, Notes on the right", "put Music in the bottom right quarter".
- **Draw:** "draw a smiley face in this sketch app" (real mouse strokes, any shape).
- **Games:** "hold W for two seconds" (keys can be held, not just tapped).
- **Restyle its replies:** "write that in red", "make it way bigger".
- **Guide without clicking:** "where do I turn on dark mode?" draws an arrow and a circle instead. Altitude only
  draws when it helps like this, never to narrate its own clicks; turn drawings off in Settings › General.
- **Keep going:** "play this game until it's over", "keep checking the page and tell me when it says shipped". Long
  and looping tasks keep looking and acting until the goal is reached or you stop them (Stop button, **Esc Esc** or
  **⌘.**). Altitude writes itself a short plan for multi-step tasks, checks the screen after each action before going
  on, and before ending a long task takes one more look to make sure it's really done.

**When something fails.** If a model call fails (the CLI or API errors or times out), Altitude retries once. If it fails
twice in a row, it stops the task and shows why ("Stopped: the model failed twice in a row. …"). Each reply is read in
full and every action is checked (known action, right arguments, coordinates on the screen) before anything runs. A
reply that is empty, cut off, plain text or holds an action it can't run is sent back to the model with what was wrong;
if that keeps happening, the task stops with the reason instead of going quiet. Actions that fail while running (an app
that doesn't exist, a window that can't be moved) are reported to the model on the next step so it can adjust.

**Passwords stay yours.** Altitude never types into a password field: it asks you to type it, then carries on.
On a Mac with two displays, it works on the display your pointer is on.

### Memory, not history

There are no conversations or task history. A session lasts from opening Altitude to closing it: within it, follow-ups
work ("now open the second result"); when you close it, the session is forgotten. Nothing about your screen is ever
written to disk.

What does carry over is **remembered preferences** ("use Apple Mail for email"). Altitude keeps them when you mention
them, and Settings › General lists them, where you can forget one or all. Settings, shortcut and model are saved
automatically. The main window opens at launch, from the Dock icon, and with **⌘0**.

Settings (**⌘,**) cover custom instructions, typing speed (Deliberate, Balanced, Fast), model speed (Default,
Fastest), drawings on screen (only when helpful, or off), keep focus, memory and reset, shortcut, providers and API
keys (stored in the Keychain), speech model, spoken replies and voice, and token budget.

### Choose a model

Settings › Models (**⌘,**, or the gear in the main window):

| Provider | Setup |
|---|---|
| Claude Code CLI (default) | install and sign in: `npm i -g @anthropic-ai/claude-code`, then `claude`. Model: `haiku` (fastest), `sonnet` or `opus` |
| Codex CLI | `npm i -g @openai/codex`, then `codex login` |
| Ollama, LM Studio, llama.cpp, MLX | run the server; pick a vision model (e.g. `qwen2.5vl`) |
| OpenAI-compatible, Anthropic, Gemini, OpenRouter, Groq | paste an API key (stored in the Keychain) |

The CLI providers run with all of the CLI's own tools, MCP servers and settings turned off: Altitude only uses them
as a model, and the CLI never touches your files. Altitude keeps one `claude` process warm in the background (for
at most 60 idle seconds) to hide its start-up time.

## How it stays light

- **Tokens:** only the newest screenshot is sent (1024 px JPEG, about 60–110 KB, "low detail"), and an unchanged
  screen isn't re-sent. Older turns fold into a short running summary under a token budget. The reply is one compact
  JSON object whose actions run while it streams. Prompt caching is used on Anthropic and the Claude Code CLI. The model
  checks its work at most once before reporting done.
- **Memory and battery:** nothing heavy loads until used. Whisper unloads after 2 idle minutes and Kokoro after 3. Idle
  CPU is 0%. The overlay is still when idle; its only animation, the orb breathing while a task runs, is drawn by Core
  Animation in the window server. Speech is spoken on a background queue, newest reply wins, and it never blocks the UI.
- **Laptops:** the overlay stays below the menu bar and the notch (safe-area aware), and windows fit a 1280×800 display.
  The recommended speech model follows the chip and memory, so an 8 GB MacBook Air gets Small, not Turbo.

## Build from source

```sh
scripts/bootstrap.sh     # whisper.cpp (universal static), sherpa-onnx + onnxruntime into ./vendor
scripts/build-app.sh     # dist/Altitude.app, .zip, .dmg; installs to ~/Applications
UNIVERSAL=0 scripts/build-app.sh   # faster, native arch only
swift run altitude-tests        # unit tests
swift run altitude-tests bench  # startup, capture, STT, TTS and first-token timings
```

This needs Xcode 16 or later (SwiftPM from Command Line Tools alone is not enough). The scripts set `DEVELOPER_DIR`.

## Layout

```
Sources/AltitudeCore   agent loop, providers (HTTP and Claude Code / Codex CLIs), screen capture, input, Whisper, Kokoro, logo, bench
Sources/AltitudeApp    SwiftUI/AppKit app: home window, overlay, annotations, settings, permission helper, hotkey
Sources/altitude-tests assert-based tests (and `bench`)
docs/research.md       research and feature checklist      docs/REPORT.md  status and benchmarks
```
