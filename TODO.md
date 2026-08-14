## Behaviours i need:

- Logout + Tower entry:
    - Press key for teleporting to town (F9)
    - Press key for logout (F8)
        - Press Ok in logout confirmation dialog
    - Pick name (indig01) from 'Fast login' section
    - Press 'Login' then 'Next' then 'Accept'
    - Move to coordinate of the Forsaken tower NPC which is pretty close from already
    - Open 'Enter Forsaken Tower' window
    - Select '6. Enter Floor B6. (Level 175 aoe)'
    - Press Ok in Confirmation Dialog

---

# `tower_relog` bring-up runbook

The behaviour is BUILT (`behaviours.odin`, seeded to `behaviours/tower_relog.bhv`) and headless-clean.
What is left is live: three recordings and one probe that could sink a third of the design.

**How to read this.** Every step says who does it. `[you]` is in the game or the REPL; `[me]` is a
change I make from what you paste back. Each stage ends in a CHECKPOINT that is worth stopping at -
if a checkpoint fails, stop there rather than pushing on, because everything after it assumes it.

Order is deliberate: the cheapest and most-informative probes first, the one that can kill the design
before any work that it would waste, and the first press that can crash the client as late as possible.

---

## Stage 0 - configure the tool  (in game, ~5 min)

I rebuilt both exes, so your running instance is stale.

1. `[you]` Close the memscan you have open. Start `.out\release\memscan-2.0.0-beta-release.exe`.
2. `[you]` `attach <pid>` - the pid of the client you want to relog, never bare `attach Neuz`.
3. `[you]` `status` -> paste it to me.
4. `[me]` Read it. Four lines have to be pinned; the rest do not matter for this:
   - `core (see/select targets)`
   - `character control (moveto/jump)` - `patrol` needs it
   - `UI window tree (wnd/npc)`
   - `UI press (wnd click / wnd menu)`
5. `[you]` Fill whatever is missing: `setup <your char name>`, then `wndpress on`, then `wndprobe`.
   `wndprobe` must be run in game and only needs doing once per client patch.

> **CHECKPOINT 0** - `status` shows all four pinned.

---

## Stage 1 - the Gardien half  ** DONE 2026-08-14 **

`wnd play tower_b6` enters Floor B6 with no mouse, from a clean start (`script run zz_probe_gardien`
for the selection, then the replay). What it took, kept because the method generalises:

- Gardien is the first NPC with a SINGLE menu entry, so the client clears the mover menu and calls
  `CWndWorld::OnCommand` directly without ever creating an entry window - there is no id to read off
  the tree. **The id is 97**, recovered from the client's own jump table:
  `wnd tree` (class vtable RVA) -> `codescan xref` (constructor) -> `codescan call` (the case body,
  opening with `push <APP_ id>`) -> `codescan <case addr>` (its jump-table slot) ->
  `codescan <byte-table addr>` (the dispatch) -> slot index -> its offset in the byte table IS the
  switch value. NB `codescan` reports the MATCH address, not the start of the printed context.
- Cross-checked against the source (`WndWorld.cpp:5636 case MMI_HEAVEN_TOWER`) - but **the live binary
  differs from that source** (stock has 6 mover-menu ids, this server 247; the source's
  `m_nChoiceNum == 6` is `>= 6` live). Always confirm in the disassembly.
- Live offsets: `CWndHeavenTower` sizeof `0x1698`, `m_nChoiceNum` `+0x1680`, `m_nListCount` `+0x1684`
  (= 6 floors, so `6. Enter Floor B6.` is row **5**); floor list is `#785`, `m_nCurSelect` at `+0x140`.

Three bugs it exposed, all fixed - none specific to this window:
1. `wnd_listbox_at` rejected `m_nCurSelect == -1`, the client's own "nothing picked". A freshly opened
   list box was invisible to `wnd select` - the state EVERY replay is in, since the interaction opens
   the window itself.
2. The item-grid reader was preferred over the list-box reader; both are structural searches and both
   matched, so the grid path clicked a point computed for a 10-wide icon grid and read a dword that
   was not the selection. Now gated on RTTI, in `cli_wnd_select` AND `interaction_select`.
3. `--in` could not take a multi-word title (the REPL splits on whitespace and leaves the quotes in),
   so the help's own `wnd click #1334 --in "Fast Weapon Dust"` could never have worked.

Plus: the recorder now drops waits for windows no action step touches, and a missing recording no
longer fails `script selftest`.

## Stage 1 (original steps, for reference)  (in game, no logout)

Done first because it needs no disruption and it de-risks the end of the chain.

6. `[you]` Stand next to Gardien. `mobs Gardien` -> paste me the line.
   - Nothing listed? Try `mobs` alone and find him. The name has to match EXACTLY (case aside) -
     if what comes back is not the bare word `Gardien`, paste it and `[me]` I fix the string in the
     behaviour.
7. `[you]` `script run zz_probe_gardien` (a scratch behaviour I wrote for this - it does nothing but
   `target Gardien` and stop). Then look at the game: is he selected?
   - Not selected -> paste me the `mobs Gardien` line. It is the name, or his HP/model reads in a way
     the selection guard refuses.
8. `[you]` With him still selected: `wnd menu` -> paste me the output.
   - **Lists entries with ids** -> that is the entry id we need. Best case.
   - **"nothing is selected"** -> step 7 did not take; back to it.
   - **Nothing / no menu** -> fine, expected given his menu never opens. We get the id in step 10.

> **CHECKPOINT 1a** - Gardien can be selected from the CLI.

9. `[you]` `wnd record tower_b6 60`, then immediately do it by hand: click Gardien, pick
   `6. Enter Floor B6.`, press Ok. Let the recorder run out.
   *(Yes, this enters the dungeon. That is the point - it is the flow we are capturing.)*
10. `[you]` `wnd show tower_b6` -> paste me.
    `[me]` I clean it up, and if the recorder never saw a menu push I hand-write the opening
    `menu <id>` step from step 8 in front of it.
11. `[you]` Leave, walk back to Gardien. `wnd play tower_b6 --dry` -> every step should resolve and no
    press happens. Paste me anything that says it cannot resolve.
12. `[you]` `wnd play tower_b6` for real.
    **This is the first live press of the whole project's riskiest kind. If the client dies, stop and
    tell me** - do not retry. It enters B6 with no mouse if it works.

> **CHECKPOINT 1b** - `wnd play tower_b6` enters Floor B6 on its own.

---

## Stage 2 - the logout half  (one logged-out excursion)

13. `[you]` Back in the world on the character you want to log out of.
    `wnd record logout_confirm 25`, then immediately press F8 and Ok the dialog by hand.
    You end up at the login screen, which is where the next step needs you.
14. `[you]` **At the login screen: `wnd tree`** -> paste me.

    > **ANSWERED FROM THE SOURCE, 2026-08-14: this is green.** `class CWndLogin : public CWndNeuz`
    > (`WndTitle.h:24`) and `BEGIN_WNDCLASS( CWndSelectChar )` (`WndTitle.h:119`), and
    > `BEGIN_WNDCLASS(X)` expands to `class X : public CWndNeuz` - which derives from CWndBase. So the
    > login dialog AND the character-select screen are ordinary windows in the same `m_pWndRoot` tree.
    > The Fast login panel itself is server-custom and not in the source, but so are the Rift and
    > quicksell windows and those enumerate fine. `wnd tree` here is now a confirmation, not a gate.
    >
    > **THE LIKELY SNAG IS PICKING THE CHARACTER, not reaching the screen.** `CWndSelectChar` keeps
    > its pick in `static int m_nSelectCharacter` and hit-tests `CRect m_aRect[MAX_CHARACTER_LIST]` in
    > OnLButtonDown - so a stock character pick is a click on a rectangle, not a button press, and
    > would not record as one. If the server's Fast login panel offers named buttons or a list, this is
    > moot (both replay). If it does not, we drive the static the way we drove the floor list. Look for
    > which it is in the `wnd tree` output.

15. `[you]` If green: `wnd record fast_login 90`, then do the whole login by hand - pick indig01,
    Login, Next, Accept. Let it run until you are back in the world.
16. `[you]` `wnd show fast_login` and `wnd show logout_confirm` -> paste me both.
    `[me]` I trim the trailing noise (a recorder left running past the last press writes waits for
    everything that closed behind you) and check each one opens with the wait it should.
17. `[you]` Worth trying, and if it works it removes the single most dangerous step: press F8 by hand
    to raise the dialog, then in the REPL `key enter`. If the dialog takes it, I drop
    `npc_run logout_confirm` from the behaviour and use `press_key enter` instead. That confirm
    destroys `CWndWorld`, which is the window the press machinery hangs its hook on - a keypress
    never touches it.

> **CHECKPOINT 2** - `wnd interactions` lists all three, and `script lint tower_relog` reports
> 0 warnings.

---

## Stage 3 - the route  (in game)

18. `[you]` `waypoints load towernpc` then `waypoints show` -> one stop named `Gardien` at
    (6981.0, 3308.1), map 1.
19. `[you]` From roughly where you land after logging in: `moveto 6980.9653 3308.0974`.
    Does the character actually walk there? This is `patrol`'s machinery with nothing else in the way.

> **CHECKPOINT 3** - the character walks to Gardien on one command.

---

## Stage 4 - dry, then live

20. `[you]` Dry-run each interaction **in the state it belongs to** - a dry run resolves real windows,
    so `fast_login` cannot dry-run from in-game and that is not a failure:
    - in the world, near Gardien: `wnd play tower_b6 --dry`
    - with the logout dialog up: `wnd play logout_confirm --dry`
    - at the login screen: `wnd play fast_login --dry`
21. `[you]` `script run tower_relog`. Watch it.
22. `[you]` If it stalls: `script` (which rule has it, which step, how long) and `script trace`.
    Paste me both. After five minutes the watchdog rule puts a red banner up and stops the run, so a
    stall is loud rather than silent.

> **CHECKPOINT 4** - one command takes you from standing in the world to standing in Floor B6.

---

## Stage 5 - tune and tidy

23. The number most likely to be wrong is `wait 8` after F9 - the town-teleport cast plus the zone
    load. Too short and F8 lands mid-cast. Edit it in the editor or in `behaviours/tower_relog.bhv`.
24. `[you]` `script delete zz_probe_gardien` once Stage 1 is done with.

---

## Things I already know can bite

- **Do not use `wnd menu <id> --force`.** That id indexes a fixed array inside the client; a wrong one
  is an out-of-bounds read in the game, not an error message.
- **A `.bhv` string argument is single-quoted**, so an embedded quote ends it early. Keep apostrophes
  out of anything you type into a block argument.
- **Variables are session-scoped, not run-scoped.** Nothing clears `phase` between runs, which is why
  the opening move is the top rule and writes `phase` as its first step. Do not reorder those rules.
- **`in_world` is true throughout a town teleport** - the character never leaves the world, it only
  moves. That is why the F9 step is followed by a fixed wait and not by a condition.
