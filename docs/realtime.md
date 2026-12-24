# Games and anything that can't wait for the model

State on 2026-12-24, with Gemini Helium (low). Most numbers are from one to three runs: rough.

## What was learned, by how much it mattered
1. **The model must not be in the loop; it must write the loop.** A look through the model takes 2.3-4.5 s, whatever is tried. A program on this Mac sees a frame and has pressed a key with the
   result on screen in 0.05 s (median of 23). So the model writes a small program (`Pilot`), 7-12 s, once, and that plays. Helium writes these well, also for games it has only a picture of.
2. **Exact numbers beat better pictures.** Helium places things within about 3 points on a full screenshot; cropping, rulers and grids made that no better. What it lacks is what happens between two looks.
   Programs got reliable once the Mac told it: where each followed thing is, how fast it runs, where each jump began, peaked and landed. Fireboy went from dying to a clean run on that.
3. **Close the loop in every move.** "Hold left 0.45 s" starts from a slightly different place each time and misses. "Hold left until x is 505, then stand still" doesn't.
4. **Let it look on while the program plays** (`Flight.swift`, after 8, 20, 40 ... s). It says OK, or writes a better program that takes over without a pause. It found a lost keyboard focus, a wrong paddle,
   a menu the program was stuck in. Judged by the picture, not the program's notes: those claimed a minute of play on a title screen.
5. **Show the moment it went wrong.** Pictures from just before a try ended made the diagnosis right ("lands on the last cactus of three"); pictures of the restart taught nothing.
6. **Numbers are tuned here, not by the model** (`tune`, `life`). Dinosaur game: a typical life went from 7 to 18 s in 4 minutes, no model calls. Only with the middle of the last five lives as the measure, and
   only when the program's idea is right: with a wrong one, 42 lives gained 1 s.
7. **Decide by time to contact, not distance**: it stays right as the game speeds up.
8. **Read text through Accessibility, not from pixels**: 1 ms and exact, against text recognition that stuck on old numbers and left the car braking for 10 s.
9. **More thinking didn't help**: medium took 12-38 s a program against 4-8 s, and got no further on the same level.
10. **Rewriting a working program breaks other parts of it.** One program for a whole level failed at a different step on nearly every try. Short parts, each checked by where things end up, hold better.

## Results
| | Before | After |
|---|---|---|
| Slow Roads, 1 minute | 0.3 km, 2 crashes | 0.6 km, none |
| Fireboy and Watergirl, level 1 | 3 deaths in 90 s, never past the second floor | finished through the app: 4:22, no deaths |
| Fireboy and Watergirl, level 2 (never tuned for) | not tried | not finished in 9 minutes; third floor of four, 2 deaths |
| Flappy Bird | 0 pipes in a minute | best 25 and still flying; other programs 1-8 a life |
| Dinosaur game, one life | about 4 s | 15-19 s |
| 2048, 1 minute | 496 | 1804 (game over after 32 s) |
| Snake (never tuned for) | 0 | 22, then stuck in the menu |
| Pong (never tuned for) | won 10-1 | won 10-1: no gain |
| OpenGuessr, until the guess is in | 17-35 s, one of five never guessed | 20-37 s, all six guessed: no faster |

OpenGuessr is limited by looks (6-10 a round), not by knowing the place: 45-500 km off in four of six, 3-111 km before, other places each time.

## How it's made
- `Pilot.swift`: the screen as a stream (up to 60 a second), JavaScript without files or network, plain keys and the mouse inside the front window only, never on buttons that send, buy or delete. Ends when you take the mouse or
  another app comes forward. `Track` follows a thing by its colors and ignores scenery that hasn't changed (a red gem beside a red figure).
- `Flight.swift`: write, run, look, improve; `Skill` keeps what reached the goal (skills.json) and goes without the model next time, until something ends up elsewhere. `Pilot.guide` is what the model reads.
- `scripts/dae pilot FILE.js` runs a program without the model: the way to work on this without using quota.
- Also fixed: `hold` of exactly one second was refused (JSON's 1 was taken for "true"); a scroll already at its end stopped the rest of a batch; a search for "more clues" had no end.

## Weak spots
- Puzzles that need a plan (Fireboy level 2): it finds the way by trying, about 15 s a try.
- Kept programs count on the game being as it was. After a drive that ended in the trees, the next one took 11 programs to get going again.
- Not tried by voice, nor in games outside the browser. "Going on from earlier programs" after a stop is untested live.

## Next, by expected gain
1. The same idea outside games: waiting for something, dragging, scrolling to a spot, forms with many fields. One program instead of one look per step.
2. A map of the level first (platforms, dangers, switches as numbers), then a plan checked against the measured jumps.
3. The model looks on in ordinary long tasks too, instead of being waited for at every step.
