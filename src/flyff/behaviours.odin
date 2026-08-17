package flyff

import "core:fmt"
import "core:time"

import "../engine"

// ===========================================================================
// The SEEDED behaviours, and the verification set.
//
// THERE IS NO SUCH THING AS A BUILT-IN BEHAVIOUR ANY MORE. `auto`, `hunt` and `sweep` used to be Odin
// procs the runtime resolved by name, with a saved file of the same name SHADOWING one - which meant
// two kinds of behaviour, two rows in the browser called `hunt`, and a Save button that silently
// created the second one. Every behaviour is a file now. These procs survive only to WRITE those files
// when they are missing (bhv_seed_defaults, called at startup and by `script reseed`), and nothing
// resolves a name through them.
//
// So editing `auto` is editing auto.bhv, full stop. Delete it and the next start writes the default
// back - which is the same escape hatch "delete the file to get the original" always was, minus the
// shadowing.
//
// TEST_BEHAVIOURS is the one registry that is still resolved by name, and deliberately: those are test
// FIXTURES rather than behaviours you run, and seeding them would put two files in the browser that
// exist only for the suite.
// ===========================================================================

Behaviour_Def :: struct {
  name:  string,
  blurb: string,
  test:  bool, // runs with nothing attached (the verification set)
  build: proc(b: ^Rule_Builder),
  route: string, // the waypoint set `patrol` walks, for a behaviour that has one
  // The behaviour's own tuning - most usefully `reach_gate = .Off`, which turns the reach gate off
  // run-wide for a map where it is simply wrong. A seeded behaviour has to be able to say this for the
  // same reason it has to be able to name a route: it is a property of the behaviour, and one that
  // only exists once somebody ticks a box in the editor is not a default.
  settings: Behaviour_Settings,
}

// Written to behaviours/ when the file is not there. Not a lookup table - nothing resolves a run
// through this; see bhv_seed_defaults.
SEED_BEHAVIOURS := [?]Behaviour_Def {
  {
    name = "auto", blurb = "the farm loop: kill whatever is around, nearest threat first",
    build = bh_auto,
  },
  {
    name = "hunt", blurb = "commit to one monster and never drop it - step around jams instead",
    build = bh_hunt,
  },
  {
    name = "sweep", blurb = "clear a painted lane, taking only what is already in reach ('sweep to x,z')",
    build = bh_sweep,
  },
  {
    name = "aoefarm",
    blurb = "AoE farm: pull groups onto you with a targeted splash (F1, or F2 for a monster standing alone), " +
    "then stand still and clear the pile with Q. Draw an area on the radar with E, save it, and name it under " +
    "the gear - the collecting wanders out of the spawn without one.",
    build = bh_aoe_farm,
  },
  {
    name = "tower_relog",
    blurb = "Reset into the Forsaken Tower: teleport to town (F9), log out (F8), log back in as indig01 from " +
    "Fast login, walk to Gardien and take Floor B6. Needs three recorded interactions - logout_confirm, " +
    "fast_login and tower_b6 - and 'wndpress on'. Record them with 'wnd record'.",
    build = bh_tower_relog,
    route = "towernpc",
    settings = {reach_gate = .Off},
  },
  {
    name = "verification",
    blurb = "Watchdog: beep and put a red banner up when the server's 'Verification' window appears over the client. " +
    "ARM IT WITH 'alwayson on verification' rather than running it - it is meant to sit above whatever you are " +
    "farming, and it never touches the farm. Needs the window tree pinned ('findwnd', or 'setup <name>'), and " +
    "does nothing at all without it.",
    build = bh_verification_watch,
  },
}

// The VERIFICATION set. Both run with nothing attached and end at a documented set of variables, which
// is how a change to the block vocabulary gets proved without a game client - script_selftest_behaviours
// runs them and checks the numbers, and `script run t_vars` still works if you name one.
//
// THERE USED TO BE TEN. Eight of them tested CONTROL FLOW - repeat counting, if/else, three-deep
// nesting, a back-edge loop, a two-armed branch, an interrupt region resuming the main program, a
// failing block taking its wired fail edge, and the same failure with no edge at all. Every one of
// those claims was about the graph, and the graph is gone; what replaced them is
// script_selftest_rules, which proves the four rules of arbitration directly against a real rule list
// (first match wins, higher preempts lower, the lower one RESUMES, a failure aborts the rest).
//
// These two survive because neither was ever about control flow. They are the only automated coverage
// of what a BLOCK does: that a variable written by one step can be read by a later condition, that
// `@name` interpolates in a value, and that `chance` rolls fresh on every ask instead of being a
// constant or a cached first answer.
TEST_BEHAVIOURS := [?]Behaviour_Def {
  {
    name = "t_vars", blurb = "variables: @name interpolation, var_is, var_below (tv_saw_d=1, tv_saw_a=1, tv_counted=3)", test = true,
    build = bh_test_vars,
  },
  {
    name = "t_random", blurb = "chance rolls fresh per ask (tr_flips=40, 0<tr_heads<40)", test = true,
    build = bh_test_random,
  },
}

// The verification set, by name. Hidden from the LISTS, not from the tool: `script run t_vars` and
// `script show t_random` still work, which is what makes them usable as verification at all.
//
// This is the ONLY name resolution that does not go through the filesystem, and the only reason it
// survives is that these are fixtures rather than behaviours.
behaviour_def :: proc(name: string) -> ^Behaviour_Def {
  for &d in TEST_BEHAVIOURS {
    if d.name == name {
      return &d
    }
  }
  return nil
}

// Write the default behaviours out for any that are missing. Called at startup and by `script reseed`.
//
// MISSING, not different: a file that exists is yours, and re-seeding over an edit would be the tool
// silently reverting your work. Deleting one is how you ask for the default back.
bhv_seed_defaults :: proc(quiet := true) -> int {
  written := 0
  for &def in SEED_BEHAVIOURS {
    if bhv_exists(def.name) {
      continue
    }
    doc, ok := bhv_from_builtin(&def)
    if !ok {
      continue
    }
    defer behaviour_doc_free(&doc)
    if bhv_save(&doc) {
      written += 1
      if !quiet {
        fmt.printfln("  wrote %s", bhv_file_path(def.name))
      }
    }
  }
  return written
}

// ===========================================================================
// THE BUILT-IN BEHAVIOURS
//
// The numbers make the migration's point better than any argument: `auto` was 19 nodes and 14 wires,
// `hunt` was 16 and 12, and each is now ONE ROW. The priority ladder did not go anywhere - it lives
// inside `kill`, which calls tc_pick_one, which IS the ladder. What went away is DRAWING it, and the
// whole Auto_Cfg layer that existed to decide which nodes got emitted.
//
// The three used to be "the same chart with different wiring", which was the honest description of a
// design where behaviour was expressed as edge placement. They are now three different sentences.
// ===========================================================================

// THE FARM LOOP. Kill whatever is around, nearest threat first.
//
// IT PRESSES ITS OWN ATTACK KEY. The key used to be deliberately blank, on the reasoning that damage
// was somebody else's job - an always-on `attack` behaviour, or the player. That was true when arming
// one was a single command you already had armed; it stopped being true when the always-on list became
// a per-session thing you have to remember, and "auto targets everything and hits none of it" is not a
// farm loop. F2 because it is the attack every other behaviour in the set already presses.
//
// Blank is still expressible - clear the key in the editor, or `kill` with no key argument - so a setup
// that really does drive damage from elsewhere loses nothing.
bh_auto :: proc(b: ^Rule_Builder) {
  rule_row(b, "Kill whatever is around", all(always()))
  rule_step(b, do_kill(key = "f2"))
}

// HUNT: commit to one monster and never drop it.
//
// This is the clearest case in the whole migration. "Never drop the target" was a flag consulted in
// four separate places inside auto_tick; then it was a chart where hold_target's fail edge pointed at
// approach instead of skip_target, plus sidestep on the approach - i.e. behaviour expressed as where
// two edges point. It is now one argument on one verb.
bh_hunt :: proc(b: ^Rule_Builder) {
  rule_row(b, "Commit to one monster and never let go", all(always()))
  rule_step(b, do_kill(key = "f2", sidestep = true))
}

// SWEEP: clear a painted lane, never leaving it.
//
// Two rows, and their ORDER is the whole rule: anything already in reach is dealt with before the lane
// is driven any further. That used to be a fail-edge chain from sweep_lane into the in-range pick.
//
// `in_range` on the kill is what keeps it on the lane - it replaces the whole ladder with the sweep
// rung, so selection can never propose a walk off the route. Without it the first aggro rung would
// pull the character away, which is the one thing sweep mode exists to prevent.
bh_sweep :: proc(b: ^Rule_Builder) {
  // NOT `always` - that would shadow the lane row below it and the sweep would never move. The
  // rule-list linter catches exactly this, and caught it here.
  rule_row(b, "Clear what is already in reach", all(mob_within("", 0)))
  rule_step(b, do_kill(key = "f2", in_range = true))

  // `lane_painted` rather than `always`: the old `always` said "this row is the fall-through", which is
  // true only in a behaviour that exists to sweep. As a condition it is portable - these two rows drop
  // into any behaviour above its normal farm row and make a right-drag on the radar mean something
  // there too, which is the whole point of the condition existing.
  rule_row(b, "Drive the painted lane", all(lane_painted()))
  rule_step(b, do_sweep_lane())
}

// AOE FARM: collect a pile, then stand still and clear it.
//
// A different loop from `auto`, not a variant of it. Instead of killing one monster at a time you cast a
// targeted splash at whichever monster has the most idle friends around it, making that whole group
// chase you; you repeat until the area is mostly angry monsters; then you stop moving and spam a
// self-centred AoE while they walk into it. Then you collect again - the survivors plus whatever
// respawned.
//
// FOUR ROWS, AND THE ORDER IS THE ENTIRE DESIGN. Each one is the answer to a trap this codebase has
// already paid for once:
//
//   - THE CLEAR ROWS SIT ABOVE THE PULL, because rules_arbitrate only lets a strictly HIGHER rule
//     preempt. Below the pull they could never run at all: `pull`'s WHEN would win every tick.
//   - THEY ARE `once`, NOT `while`. A while rule is stopped the instant its WHEN goes false, so a clear
//     triggered by "twelve on me" would be yanked off the job at the eleventh corpse and go back to
//     collecting mid-fight. `once` latches and runs the step to completion; the step's own `until` is
//     the real terminator. Same distinction that abandoned a boss mid-kill in `wilds`.
//   - THE PULL'S WHEN IS `free_mobs 1`, NOT `always`. With `always` it would win the list and then abort
//     at 2Hz once there was nothing left to collect, and everything below it would only ever run inside
//     a 500ms backoff window - the starvation livelock, in its flip-flopping form. As a condition it
//     simply goes false and hands over cleanly.
//   - ROW 4 IS THE FLOOR. `free_mobs` cannot afford a reach raycast per candidate at tick rate, so it
//     can report monsters `pull` will refuse. If that happens while something is hitting us, row 4 makes
//     sure the character is at least fighting rather than standing still failing to pick.
//
// Both clear rows re-arm themselves: after a clear nothing is on you, their conditions go false, the
// latch clears.
//
// NO ROUTE AND NO AREA are named here. An AoE farm is one spot, not a walk - and the geo-fence is what
// stops the collecting wandering out of the spawn (monsters de-aggro once dragged too far from where
// they were pulled). Draw one with E on the radar, save it, and name it in the gear popup; naming a
// fence this file cannot know about would only produce a lint warning on a fresh install.
//
// The keys and the six numbers are all arguments, so tuning is an edit in the editor rather than a
// rebuild. F1 splash / F2 single / Q clear are placeholders that match nothing in particular.
bh_aoe_farm :: proc(b: ^Rule_Builder) {
  ZONE :: f32(45) // how far out "the spawn" reaches, for every count and every clear
  CAP :: 12 // how many on you is a big enough pile
  LEFT :: 3 // fewer idle monsters than this and the zone is picked clean

  rule_row(b, "The pile is big enough - clear it", all(aggro_on_me(ZONE, CAP)), fire_on_edge = true)
  rule_step(b, do_aoe("q", ZONE, target = true), all(not(aggro_on_me(ZONE))))

  rule_row(
    b, "The zone is picked clean - clear what I have",
    all(aggro_on_me(ZONE), not(free_mobs(LEFT, ZONE))), fire_on_edge = true,
  )
  rule_step(b, do_aoe("q", ZONE, target = true), all(not(aggro_on_me(ZONE))))

  rule_row(b, "Collect another group", all(free_mobs(1, ZONE)))
  rule_step(b, do_pull("f1", single_key = "f2", radius = 6, cast_range = 18))

  rule_row(b, "Something is on me and nothing above worked", all(aggro_on_me(ZONE)))
  rule_step(b, do_aoe("q", ZONE, target = true), all(not(aggro_on_me(ZONE))))
}

// TOWER RELOG: teleport to town, log out, log back in on another character, and enter the dungeon.
//
// THE FIRST BEHAVIOUR THAT OUTLIVES ITS OWN CHARACTER, and that is what makes it shaped differently
// from everything above. For most of the minute it takes there is no player object, no world and no
// route to walk - so the four rows are not four things to do, they are four PLACES THE CLIENT CAN BE,
// and each one hands over by leaving the client somewhere the next row recognises.
//
// WHY A PHASE VARIABLE when the rule list is meant to make positions unnecessary. Because the world
// cannot tell these phases apart on its own: `in_world` is just as true standing in town at the start
// as it is after the relog, so a row gated on the world alone would fire at tick 1 and skip the whole
// point. The variable is what distinguishes "before" from "after" here.
//
// EVERY ROW IS `once`. A rule list has no end, so an `always` row would come back round and press F9
// again the moment anything below it finished - the edge latch is what makes a one-way sequence
// expressible at all (see bh_test_vars, which uses the same trick to spell "do this at the start").
// The cost is that an aborted row cannot retry, which is exactly why row 1 exists.
//
// SO THE ORDER HERE IS SEQUENCE, NOT URGENCY, which is the one thing to keep in mind before moving a
// row: a latched `once` rule steps aside for ever, so each row simply hands the list to the one below
// it. Everywhere else in this file position means "interrupt what is running", and it still does -
// that is precisely what row 1 uses it for.
//
// THE ROWS RUN TOP TO BOTTOM AND THAT IS LOAD-BEARING, not just tidy. Variables are SESSION-scoped, not
// run-scoped: `script run tower_relog` does not clear them (script_selftest_behaviours has to clear
// them by hand, which is the proof), so a second run starts with `phase` still holding whatever the
// first one left. With the opening move BELOW the phase rows, that stale value would win tick 1 and the
// run would skip straight to walking at the NPC without ever logging out. Above them it cannot: only a
// strictly higher rule preempts, so row 2 takes the list on tick 1 whatever `phase` says and its first
// step overwrites it.
//
// ROW 1 IS THE WATCHDOG, and it is not decoration. Every other row can abort - a dialog that never
// opens, a login screen that looks different, an NPC that walked off - and because they are `once`,
// aborting means the run goes quiet rather than looping. Five minutes is far longer than the whole
// sequence takes and far shorter than a farming session, so it turns "it silently did nothing" into a
// red banner. It is the shape module_help recommends for a time limit: a rule, not a mode.
//
// THREE RECORDINGS, deliberately not three hardcoded press sequences. Every window in this chain is
// server-custom (the Fast login panel, the tower's floor list) so nothing about them is knowable from
// the client source - `wnd record` captures the ids AND the waits between them, which is what makes the
// replay re-sync against server latency instead of guessing at sleeps. See interaction.odin.
bh_tower_relog :: proc(b: ^Rule_Builder) {
  // The NPC that takes you into the tower. A literal because a seeded behaviour is a starting point you
  // edit - `script show tower_relog` prints it and the editor makes it a text field. It must be the
  // EXACT name, case aside: name_matches compares whole strings, not fragments.
  NPC :: "Gardien"
  // The map F9 lands you on, and the one Gardien stands on - it is the `map` line of the towernpc
  // waypoint set, so the two cannot drift apart without the route breaking too.
  TOWN_MAP :: 1

  rule_row(b, "Watchdog - a relog does not take five minutes", all(after_minutes(5)), fire_on_edge = true)
  // No quotes in the message: a .bhv string argument is single-quoted, so an embedded quote ends it
  // early and the rest of the line is read as the next argument. The round-trip selftest catches it.
  rule_step(b, do_alert("tower relog stalled - script trace says where", "danger", 0))
  rule_step(b, do_stop())

  // The opening move: `once` against `always` is how a rule list says "at the start".
  //
  // THE WAIT AFTER F9 ENDS WHEN THE TELEPORT LANDS, not after a fixed count. It has to cover a cast
  // plus a zone load, and F8 pressed a moment too early logs you out at the FARM SPOT rather than in
  // town - so a fixed number is either too slow every single run or occasionally wrong, and 8 seconds
  // was visibly the former. `on_map` is the honest test: at_position compares x/z only, so a dungeon
  // can sit on top of a town coordinate, and `in_world` stays true across a teleport for most of it.
  // The 25 is only a ceiling now; the step ends the moment the map is TOWN_MAP.
  rule_row(b, "Teleport to town, then log out", all(always()), fire_on_edge = true)
  rule_step(b, do_var("phase", "logout")) // FIRST, so a stale phase from an earlier run cannot survive
  rule_step(b, do_key("f9"))
  rule_step(b, do_wait(25), all(on_map(TOWN_MAP)))
  rule_step(b, do_key("f8"))
  rule_step(b, do_npc_run("logout_confirm"))
  rule_step(b, do_var("phase", "login"))

  // BOTH ROWS OF THIS CONDITION MATTER. `phase` alone would fire while the client was still tearing the
  // world down, and `window_open` alone would fire if that panel were ever on screen for another reason.
  // Together they say "the logout finished AND the login screen is up", which is the only moment the
  // recording below was made in.
  rule_row(b, "Log back in as indig01", all(var_is("phase", "login"), window_open("Fast login")), fire_on_edge = true)
  rule_step(b, do_npc_run("fast_login"))
  rule_step(b, do_var("phase", "enter"))

  // `patrol` walks the one stop of the `towernpc` route, so where Gardien stands is an editable
  // waypoint rather than a number baked in here. `in_world` is what holds this row off through the
  // whole world load. The wait after the target is for the server to acknowledge the selection - the
  // menu answer inside the recording is refused outright if GetObjFocus() is still NULL when it lands
  // (interaction_step_run).
  // THREE ROWS, and none is redundant: the phase says the login finished, `in_world` says the character
  // is built and drawable, and `on_map` says the world that got built is the RIGHT one. Without the last
  // of those the route could start walking during a load that lands somewhere else.
  rule_row(
    b, "Walk to " + NPC + " and take Floor B6",
    all(var_is("phase", "enter"), in_world(), on_map(TOWN_MAP)), fire_on_edge = true,
  )
  rule_step(b, do_patrol())
  rule_step(b, do_target(NPC))
  rule_step(b, do_wait(0.5))
  rule_step(b, do_npc_run("tower_b6"))
  rule_step(b, do_stop())
}

// THE VERIFICATION WATCHDOG. Shout when the server puts its anti-bot window up. (Nothing to do with the
// test fixtures below, which this file has always called "the verification behaviours" - this one is a
// behaviour you actually arm.)
//
// IT IS ARMED, NOT RUN. `alwayson on verification` puts this row above whatever is farming, where
// globals_tick reads it every tick whether something is running or not. Running it with `script run`
// would work, but it would be the only thing running, which is the opposite of the point.
//
// ONE ROW AND NOTHING ELSE, because noticing is the whole job: the alert is a `start`-only step, so the
// behaviour underneath is suspended for exactly one tick and then resumes mid-flight. Anything more
// here - stopping, logging out, pressing at the window - is a decision about YOUR account that a
// watchdog has no business making on its own.
//
// EDGE-TRIGGERED, so it fires once per appearance rather than once per tick. globals_tick forces that
// on any armed row whatever it says, but `fire_on_edge` is set anyway so the file is honest if it is
// ever run directly: level-triggered, a window that stays up would restart the envelope and beep at
// tick rate for as long as it was there.
//
// THE BEEP IS THE POINT, not the banner. The banner is drawn on the radar window, and the case this
// exists for is the one where you are not looking at it - alert's own `beep` flag is a MessageBeep, the
// only half that still reaches you with the radar shut. 30 seconds because a fade is kinder than a
// banner that has to be dismissed, and long enough to still be up if you were only in the next room.
//
// The title is a case-insensitive SUBSTRING, so "Verification", "Verification Code" and "Bot
// Verification" all match. It is a plain argument: retune it in the editor if the server renames it.
bh_verification_watch :: proc(b: ^Rule_Builder) {
  rule_row(b, "The verification window is up", all(window_open("Verification")), fire_on_edge = true)
  rule_step(b, do_alert("VERIFICATION WINDOW", "danger", 30, beep = true))
}

// ===========================================================================
// THE VERIFICATION BEHAVIOURS
// ===========================================================================

// The read half of the variable story. Four claims, each failing a different way:
//
//   tv_saw_d=1   - the first test took its turn while tv_dir was still "D", matched case-insensitively
//   tv_dir=A     - `var tv_dir @tv_next` copied one variable into another, i.e. a VALUE interpolated
//   tv_saw_a=1   - and the rule below it then saw the NEW value, so a rule's condition is re-read
//   tv_counted=3 - var_below bound a `while` rule, so a numeric read works on text written by `add`
//
// Rule 1 is `once` against `always`, which is how a rule list spells "do this at the start": the
// condition never goes false, so the edge latch means it can never fire twice.
bh_test_vars :: proc(b: ^Rule_Builder) {
  rule_row(b, "Seed the values", all(always()), fire_on_edge = true)
  rule_step(b, do_var("tv_dir", "D"))
  rule_step(b, do_var("tv_next", "A"))

  rule_row(b, "Saw D, and flip to whatever tv_next holds", all(var_is("tv_dir", "d")), fire_on_edge = true)
  rule_step(b, do_add("tv_saw_d", 1))
  rule_step(b, do_var("tv_dir", "@tv_next"))

  rule_row(b, "Saw A", all(var_is("tv_dir", "A")), fire_on_edge = true)
  rule_step(b, do_add("tv_saw_a", 1))

  // A `while` rule bounded by a numeric read of the counter it is incrementing. If var_below compared
  // text instead of numbers this would either never stop or stop on the first pass.
  rule_row(b, "Count to three", all(var_below("tv_counted", 3)))
  rule_step(b, do_add("tv_counted", 1))
}

// The randomness the look-alive behaviours are built from, and the one claim worth making about it:
// `chance` is rolled FRESH on every ask. The two ways that breaks are a roll that is really a constant
// and a roll armed once and then cached for every later visit; both show up here as tr_heads landing
// on exactly 0 or exactly 40.
//
// 40 flips: heads hitting either end has probability 2^-39, so "strictly between" is a safe assertion.
// The two rows share the counter, so every tick is exactly one flip whichever of them wins - the top
// row is the heads case and the bottom is the tails case.
bh_test_random :: proc(b: ^Rule_Builder) {
  rule_row(b, "Heads", all(var_below("tr_flips", 40), chance(50)))
  rule_step(b, do_add("tr_heads", 1))
  rule_step(b, do_add("tr_flips", 1))

  rule_row(b, "Tails", all(var_below("tr_flips", 40)))
  rule_step(b, do_add("tr_flips", 1))
}

// --- the verification run ---------------------------------------------------------------------------

// Run both verification behaviours headlessly and check what they left behind. Synchronous: it drives
// rules_tick by hand rather than waiting on the watcher thread, and neither fixture depends on
// wall-clock time, so the suite cannot go flaky on a slow machine.
script_selftest_behaviours :: proc(session: ^Session) {
  fmt.println("  --- verification behaviours ---")
  fails := 0
  ALL_VARS :: []string {
    "tv_dir", "tv_next", "tv_saw_d", "tv_saw_a", "tv_counted", "tr_flips", "tr_heads",
  }
  get :: proc(session: ^Session, name: string) -> string {
    v, _ := engine.session_var_get(&session.eng, name)
    return v
  }
  run :: proc(session: ^Session, name: string, ticks: int, fails: ^int) -> bool {
    script_stop(session)
    for v in ALL_VARS {
      engine.session_var_set(&session.eng, v, "")
    }
    script_cmd_run(session, []string{name})
    if !session.script.active {
      fmt.eprintfln("  FAIL: '%s' refused to start", name)
      fails^ += 1
      return false
    }
    for _ in 0 ..< ticks {
      ctx := Behaviour_Context {
        session = session,
        now     = time.now()._nsec,
        board   = &session.bh_board,
      }
      rules_tick(&ctx)
    }
    return true
  }

  if run(session, "t_vars", 20, &fails) {
    check :: proc(session: ^Session, name, want: string, fails: ^int) {
      if got := get(session, name); got != want {
        fmt.eprintfln("  FAIL: t_vars left %s='%s', expected '%s'", name, got, want)
        fails^ += 1
      }
    }
    check(session, "tv_saw_d", "1", &fails)
    check(session, "tv_dir", "A", &fails)
    check(session, "tv_saw_a", "1", &fails)
    check(session, "tv_counted", "3", &fails)
  }

  // 40 flips need 40 ticks (one rule runs per tick); 80 gives the list room to settle with both rows
  // false, which is also the state it has to be able to reach.
  if run(session, "t_random", 80, &fails) {
    if get(session, "tr_flips") != "40" {
      fmt.eprintfln("  FAIL: t_random flipped %s times, expected 40", get(session, "tr_flips"))
      fails += 1
    }
    heads := get(session, "tr_heads")
    if heads == "" || heads == "0" || heads == "40" {
      fmt.eprintfln("  FAIL: t_random got %s heads out of 40 - 'chance' is not rolling per ask", heads == "" ? "0" : heads)
      fails += 1
    }
  }
  script_stop(session)
  for v in ALL_VARS {
    engine.session_var_set(&session.eng, v, "")
  }
  if fails == 0 {
    fmt.println("  PASS: variables interpolate and read back, and 'chance' rolls fresh on every ask")
  }
}
