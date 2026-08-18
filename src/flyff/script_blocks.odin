package flyff

import "core:fmt"
import "core:strconv"
import "core:strings"

import rl "vendor:raylib"

import "../engine"

// ===========================================================================
// The block catalog - the single source of truth for what a behaviour script can DO and NOTICE.
//
// One table entry per block. The same entry drives the parser, the unparser (`script show`), the
// `script blocks` listing, the pre-run availability check, and - later - a node editor's palette
// and port list. Adding a block means adding a row plus its procs; nothing else has to learn
// about it. Same shape as PRESETS (preset.odin) and setup_groups (setup.odin).
//
// AVAILABILITY IS PART OF THE CATALOG. A block whose functionality does not exist yet (chat, key
// presses, NPC menus) is still listed, with `avail` reporting what it needs. It parses, `script
// blocks` shows it as [--] with the reason, and `script run` refuses UP FRONT rather than dying
// halfway through a run. That makes this table the feature's roadmap as well as its dispatch.
//
// PHASES. A long-running action is start-then-poll, which is exactly the state machine's
// Enter/Update/Exit (see engine/statemachine.odin):
//   start -> Enter   : issue the thing (write the destination, turn auto on)
//   poll  -> Update  : has it finished? (arrived, kill quota met)
//   exit  -> Exit    : undo whatever start did, on ANY exit - completion, abort, detach, or a
//                      script that stopped. This is the half the old hardcoded modes never had,
//                      and it is why `script stop` mid-walk actually halts the character.
// ===========================================================================

// --- parameters -----------------------------------------------------------------------------

// How one argument is parsed, stored, and printed back. Coord takes TWO num slots (x,z);
// everything else takes one slot of its storage class.
//
// The last five are ALL one string slot and are parsed, written and round-tripped identically - they
// differ only in what the node editor offers you and what the linter is allowed to say. That is the
// point: `.Str` used to mean a key name, a variable name, a monster name, a player name, an NPC name,
// a path name, a chat fragment and a whole command line, so every one of them drew as the same bare
// text box and the first feedback you got was a run that died. A kind is the cheapest place to put the
// answer, because every row already fills one in.
Param_Kind :: enum {
  Num,      // any number
  Duration, // seconds (float)
  Percent,  // 0-100
  // x,z. TWO num slots for the literal, plus ONE string slot for the case the numbers cannot hold:
  // `walk_to @spot`. Empty string = the numbers are the value, which is every chart written so far
  // and every literal written from now on. See script_coord.
  Coord,
  Str,      // free text - what is LEFT once the kinds below have claimed their meanings
  Names,    // a comma-separated monster-name list, stored verbatim (parse_target_names splits it)
  Mob,      // ONE monster name
  Key,      // a key name (KEY_NAMES is the corpus; vk_from_name is the judge)
  Var_Name, // NAMES a variable rather than referencing one - `dir`, never `@dir`
  Choice,   // one of a fixed set, spelled out by the row's `choices`
  // Names a BEHAVIOUR DOCUMENT - which sub-chart a call node runs. Its corpus is the sub-chart
  // registry, the way .Var_Name's is the chart's own variables: derived from what exists right now,
  // not from a table.
  Chart_Name,
  // Names a RECORDED NPC INTERACTION (interaction.odin) - one of the .npc files under interactions/.
  // Same shape as .Chart_Name and for the same reason: the corpus is the directory as it stands, so a
  // freshly recorded interaction is offered without anything having to be told about it.
  Interaction_Name,
}

// Is this kind stored in a string slot? Eight of the twelve are, and the count is what param_slot walks.
param_kind_is_str :: proc(k: Param_Kind) -> bool {
  switch k {
  case .Str, .Names, .Mob, .Key, .Var_Name, .Choice, .Chart_Name, .Interaction_Name:
    return true
  case .Num, .Duration, .Percent, .Coord:
    return false
  }
  return false
}

Param_Spec :: struct {
  name:     string, // the parser / file / `script show` spelling. NOT a label.
  kind:     Param_Kind,
  optional: bool,
  def:      f64, // default when optional and omitted (numeric kinds only)
  // What the number MEANS, for the human-facing renderer only (script_prose.odin). .Duration already
  // implies seconds and .Percent implies %, so this is for the cases that would otherwise read as a
  // bare number: world units, and the one Duration measured in minutes rather than seconds. The
  // special value "bool" prints on/off - a 0/1 flag is a number to the parser and to the file, and
  // making it a Param_Kind of its own would ripple through every generic consumer to buy nothing.
  // (The node editor DOES draw a "bool" as a checkbox; that is a widget choice, not a storage one.)
  unit:     string,
  // The human half. The chart options panel is GENERATED from these rows, so a parameter without a
  // title is an unlabelled knob and a parameter without help is one you have to read the source to
  // set. script_selftest_meta fails when either is empty, which is what stops a new block landing
  // undocumented. `title` is the label; `help` is one sentence saying what it does and - for an
  // optional one - what its default means.
  title:    string,
  help:     string,
  min_value, max_value: f64, // drag/slider clamp. Both 0 = unbounded.
  // .Choice only: the values offered. A SUGGESTION, not a constraint - the field still takes free
  // text, because `@name` has to be typable into anything (a chart that picks its own key at run time
  // is the whole reason variables exist). The linter warns about a value outside the set; it never
  // refuses one.
  choices:  []string,
}

// WHICH SLOT A PARAMETER LIVES IN. The two storage classes are counted SEPARATELY: the n'th numeric
// parameter is nums[n] and the m'th string parameter is strs[m], regardless of how they interleave.
// So `kills_of <name> <n>` is strs[0] + nums[0], NOT strs[0] + nums[1].
//
// Every generic consumer already derives this - bhv_parse_params, script_write_params, and the node
// editor's inspector all walk the spec with two cursors - but a block's own start/fired proc indexes
// the payload BY HAND, and that is where the two can silently disagree. They did: kills_of and
// player_named_near read nums[1] while the file format wrote nums[0], so a saved .bhv came back with
// the number zeroed, and mob_within's builder stored a radius the block never read. Nothing crashes
// and `script show` looks right, because the renderer and the reader agreed with each other.
//
// param_slots is the one derivation; script_selftest_payload proves every row round-trips through it.
// If you hand-index a payload in a block proc, index it the way this says.
//
// A .Coord claims BOTH: nums[num_slot] and nums[num_slot+1] for the literal, strs[str_slot] for the
// `@spot` case. Every other kind uses one or the other, and param_slot hands back whichever one that
// is. (No block today has a .Coord followed by a string argument, so nothing was renumbered when the
// Coord started consuming a string slot - but the derivation is what keeps that true if one appears.)
param_slots :: proc(spec: []Param_Spec, i: int) -> (num_slot: int, str_slot: int) {
  ni, si := 0, 0
  for p, k in spec {
    if k == i {
      return ni, si
    }
    switch p.kind {
    case .Num, .Duration, .Percent:
      ni += 1
    case .Coord:
      ni += 2
      si += 1
    case .Str, .Names, .Mob, .Key, .Var_Name, .Choice, .Chart_Name, .Interaction_Name:
      si += 1
    }
  }
  return 0, 0
}

// The one slot a non-Coord argument lives in. A .Coord answers with its NUMERIC slot; ask
// param_slots for its string half.
param_slot :: proc(spec: []Param_Spec, i: int) -> int {
  num_slot, str_slot := param_slots(spec, i)
  if i >= 0 && i < len(spec) && param_kind_is_str(spec[i].kind) {
    return str_slot
  }
  return num_slot
}

// A parsed block instance. Deliberately a flat fixed payload rather than a per-kind union: it
// keeps the table generic, makes the whole step POD (no ownership beyond `strs`), and gives a node
// editor a fixed port layout to bind to.
Script_Action :: struct {
  kind: Script_Action_Kind,
  nums: [4]f64,
  strs: [2]string, // owned by the Script_Run that parsed them
}

Script_Event :: struct {
  kind:   Script_Event_Kind,
  nums:   [4]f64,
  strs:   [2]string, // owned by the Script_Run that parsed them
  // `not <event>` - the negation lives on the EVENT rather than on the step, so one implementation
  // covers every site an event can appear: if / while / until / wait_for / on. Without it every
  // predicate would need a hand-written inverse twin (the way no_mob_in_range mirrors mob_in_range),
  // which does not scale past a handful of blocks.
  negate: bool,
}

// A CONDITION: one or more events, joined by all-of or any-of.
//
// Every place that takes a condition takes one of these - a branch, a wait, a watcher's trigger, an
// action's `until`. There are deliberately NO boolean nodes on the canvas: a second kind of wire
// (data, feeding a control node) would have doubled what a reader has to understand, to express
// something that is really a property of the test itself. Rows in a list are what people already draw
// when they write a rule down.
//
// Row 0 is EMBEDDED rather than sitting in the array, which is the whole reason this could be dropped
// in: `condition.kind`, `condition.strs[0]` and `condition.negate` still mean row 0, so the hundred
// places that only ever cared about one event did not have to change, and a one-row condition is
// byte-identical in the file to what an event used to write.
//
// `row_count` counts ALL rows including row 0, and 0 is read as 1 - so a zero-valued Script_Condition
// is one empty event, exactly what a zero-valued Script_Event was. Iterate with condition_row_count,
// never with the field.
SCRIPT_MAX_CONDITION_ROWS :: 4

Script_Condition :: struct {
  using first_row: Script_Event,
  extra_rows:      [SCRIPT_MAX_CONDITION_ROWS - 1]Script_Event, // rows 1 .. row_count-1
  row_count:       int,
  match_any:       bool, // false = every row must hold; true = one is enough
}

// How many rows this condition really has. 0 is stored by everything that never set it, and means one.
condition_row_count :: proc(condition: Script_Condition) -> int {
  return condition.row_count <= 1 ? 1 : min(condition.row_count, SCRIPT_MAX_CONDITION_ROWS)
}

// Row <index>, for read-only walks. Row 0 is the embedded one.
condition_row :: proc(condition: Script_Condition, index: int) -> Script_Event {
  return index == 0 ? condition.first_row : condition.extra_rows[index - 1]
}

// Row <index> for mutation. Same split, and the one place that has to know about it.
condition_row_ptr :: proc(condition: ^Script_Condition, index: int) -> ^Script_Event {
  return index == 0 ? &condition.first_row : &condition.extra_rows[index - 1]
}

// Wrap a single event as a one-row condition. The bridge for every existing caller that has an event.
condition_of_event :: proc(ev: Script_Event) -> Script_Condition {
  return Script_Condition{first_row = ev, row_count = 1}
}

// Append a row. Returns false when the condition is already full. The caller owns <event>'s strings on
// the way in and the condition owns them afterwards.
condition_add_row :: proc(condition: ^Script_Condition, event: Script_Event) -> bool {
  rows := condition_row_count(condition^)
  if rows >= SCRIPT_MAX_CONDITION_ROWS {
    return false
  }
  condition_row_ptr(condition, rows)^ = event
  condition.row_count = rows + 1
  return true
}

// Remove row <index>, shifting the rest down. Frees that row's strings - it is being deleted, and
// nothing else holds them. Refuses to remove the last row: a condition with no rows would render as
// nothing and evaluate as nothing, where an empty ROW at least says "pick a condition".
condition_remove_row :: proc(condition: ^Script_Condition, index: int) -> bool {
  rows := condition_row_count(condition^)
  if rows <= 1 || index < 0 || index >= rows {
    return false
  }
  removed := condition_row_ptr(condition, index)
  delete(removed.strs[0])
  delete(removed.strs[1])
  for shift := index; shift < rows - 1; shift += 1 {
    condition_row_ptr(condition, shift)^ = condition_row(condition^, shift + 1)
  }
  condition_row_ptr(condition, rows - 1)^ = {}
  condition.row_count = rows - 1
  return true
}

Step_Status :: enum {
  Running,
  Done,
  Failed,
}

// Per-instance event bookkeeping. Each `until` / `if` / `while` / `wait_for` / `on` site gets its
// own, armed when the site is entered - so `until kills 50` counts from where IT started, and two
// sites watching the same event never share a baseline.
Event_State :: struct {
  armed_at:  i64,
  base_i64:  i64, // baseline counter (kills, penya, ...)
  next_poll: i64, // throttle deadline for events that cost something to check
  armed:     bool,
  latched:   bool, // edge-detection for `on` watchers - see script_interrupts
}

// One Event_State per row of a Script_Condition, plus the LATCH for the condition as a whole. The latch
// belongs to the condition rather than to a row: an `on` watcher fires on the false->true edge of the
// whole test, and a per-row latch would fire on whichever row happened to flip.
Condition_State :: struct {
  rows:    [SCRIPT_MAX_CONDITION_ROWS]Event_State,
  latched: bool,
}

// Per-instance action scratch, reset by the pc walker when the step is entered.
Step_Scratch :: struct {
  started_at:  i64,
  wp:          [3]f32, // waypoint (walk-style actions)
  best:        f32,    // closest distance seen (progress watchdog)
  progress_at: i64,
  flag:        bool,   // per-action spare (e.g. "start already issued")
  deadline:    i64,    // absolute end time (wait_random rolls its duration once, on entry)
  // How long a patrol stop holds on arrival, read off the waypoint in start.
  dwell_ns:    i64,
  // A patrol leg's TRUE destination, as opposed to `wp` which is the point currently being walked to.
  // The two differ while a stalled leg is stepping around an obstacle: the sidestep buys a different
  // line, not a different destination, so arrival has to keep being measured against the stop itself.
  leg_dest:    [3]f32,
  // When this step's poll last ran. A suspended step keeps its scratch and is RESUMED rather than
  // restarted (Rule_Frame.entered), so without this a leg that was cut into by a kill would come back
  // to a progress watchdog that had been counting the whole fight as a stall.
  polled_at:   i64,
  // Consecutive HOP ARRIVALS at which the approach found the target unreachable. Its own counter and
  // not `fails`, which the waypoint watchdog zeroes on every metre of progress - and walking a fresh
  // hop is progress, so a debounce built on `fails` could never reach two and the probe would stay the
  // one-shot it was. See the arrival probe in approach_poll.
  reach_blocked: int,
  // The key press_key actually put down, resolved once in start. Re-resolving it in exit would re-read
  // the argument, and an argument can be `@dir` - so a variable that changed in between would release a
  // key that was never pressed and leave the real one down.
  vk:          u32,
  // Which leg of a multi-phase verb is running (Kill_Phase). One integer rather than a phase per verb:
  // a step is only ever in one verb, and the alternative is a field here per coarse block.
  phase:       int,
  // Target-holding actions (hold_target, approach) keep their whole watch state here rather than on
  // Session. That is the point of the migration: the stuck window, the combat-grace stamp and the
  // reach debounce belong to the BLOCK that is watching, so they are torn down with it and two charts
  // can never share one baseline.
  obj:         uintptr, // the object this step latched onto
  hp_last:     i64,     // its last seen HP
  hp_drop_at:  i64,     // when that HP last FELL - the combat-grace stamp
  probe_at:    i64,     // next reach-probe deadline
  fails:       int,     // consecutive failed probes (debounce) / side-step attempts
  // The motion clock (see the walk-stall watch). Separate from `best`/`progress_at` because they answer
  // different questions: those watch the DISTANCE to the waypoint, these watch whether the character is
  // covering ground at all. walk_motion_ref is where it last demonstrably was, walk_moved_at when, and
  // walk_samples how many consecutive polls have seen it there since - a leg that was not being polled
  // has not been observed, and must not be judged.
  walk_motion_ref: [3]f32,
  walk_moved_at:   i64,
  walk_samples:    int,
  // When a NEW destination was last written for this step - the grace, because the character turns
  // before it walks. Only a change of direction earns one, which is why re-stating the same
  // destination has a stamp of its own rather than sharing this.
  walk_aimed_at:   i64,
  // When the current destination was last re-stated. A rate limit and nothing else: it must never feed
  // a clock, or a walk that keeps being taken off us could be re-issued forever and never judged.
  walk_reaimed_at: i64,
  // When the motion clock was last sampled. A long gap means this step was not running, which is not
  // the same fact as the character not moving - see walk_motion_tick.
  walk_ticked_at:  i64,
  // Free recovery rungs spent on the current stall. Re-earned by actually getting closer, so one jam is
  // one nudge however long the leg is.
  walk_nudges:     int,
  // When the current unproductive stretch began - the wall-clock budget above the rung count, so a leg
  // whose rungs are cheap (a jam is called in under a second) still cannot grind forever.
  walk_stall_since: i64,
  // A patrol leg's closest approach to the STOP, as opposed to `best` which tracks whatever point is
  // being walked to right now. Ground made toward the stop is what proves a recovery worked, and it is
  // the only thing that buys back the rungs the recovery spent.
  leg_best:    f32,
  // Progress against the TARGET, as opposed to `best`/`progress_at` which watch the current WAYPOINT.
  // approach needs both: reaching every waypoint you aim at while the mob walks away from you at the
  // same speed is perfect waypoint progress and no progress at all, and the waypoint watchdog cannot
  // see it because each new hop resets it.
  target_best:        f32,
  target_progress_at: i64,
  // .Loop's iteration count. It lives on the NODE rather than on the run's loop stack because a graph
  // loop can be entered from anywhere and left by an edge that never comes back through the head -
  // a stack frame would be pushed and never popped. loop_active says "I am mid-loop", which is what
  // distinguishes arriving fresh from coming back round.
  loop_active:   bool,
  loop_remaining:   int,
}

// --- kinds ----------------------------------------------------------------------------------

Script_Action_Kind :: enum {
  None,
  Wait,
  Var,
  Add,
  Read_Value,
  Stop,
  Fail,
  Wait_Random,
  // THE VERB. One block for the whole kill chain - scan, pick, lock, walk in, fight, count. It replaces
  // the fourteen fine-grained blocks below it, which existed because a graph had to draw the chain as
  // wires. A list does not, and the chain was never actually varied: `dungeon_aoe` spends eight nodes
  // saying "kill something", twice. See script_kill.odin.
  Kill,
  Aoe, // press one key while anything is in the circle
  Aoe_Roam, // walk to a monster the last ground zone did not cover, drop one there, move on
  Pull, // target the monster with the most loose neighbours and cast a splash at it, to drag the group onto us
  Patrol, // walk to the next stop of a route, then hand control back
  Route_Goto, // send the route cursor back to a stop, so the next patrol walks there again
  Sweep_Lane,
  Walk_To,
  Walk_By,
  Jump,
  Jump_To,
  Jump_By,
  Target,
  Farm,
  Sweep_To,
  Alert,
  Alert_Clear,
  Pause,
  Run_Cmd,
  // Replay a recorded NPC interaction (interaction.odin) - the menu answer, the presses, the row
  // selections and the waits between them, as one step.
  Npc_Run,
  Press_Key,
  Key_Down,
  Key_Up,
}

Script_Event_Kind :: enum {
  None,
  Always,
  Never,
  Kills,
  Kills_Of,
  Elapsed,
  Inv_Full,
  Penya_At,
  Mob_In_Range,
  No_Mob_In_Range,
  Aggro,
  // The complement of Aggro, and the one an AoE farm's collect phase is steered by: monsters that are
  // NOT coming for you yet are the ones still worth pulling. Separate from `not aggro` because the
  // question is "how many are LEFT", not "is the count zero" - and a count needs its own threshold.
  Free_Mobs,
  Player_Near,
  Player_Named_Near,
  Hp_Below,
  Target_Hp_Below,
  At_Position,
  Pet_Active,
  Focus_Lost,
  Focus_Live,
  Picked,
  Target_Died,
  Target_Within,
  Target_Reachable,
  Chance,
  Stuck,
  // YOUR keyboard, not the game's world. The one condition that is about the person at the desk: it
  // reads the physical key state, so a rule can be armed and left sitting there until you ask for it.
  Key_Pressed,
  // Reading the script's own scratch values. THREE kinds rather than one with a comparison argument:
  // a comparison would have to live in a numeric slot (both string slots are taken by the name and the
  // value), so the file would read `var_is dir 0 D` and the .bhv format would stop being legible. The
  // negative halves come free from `not`, which every condition row already draws: `not var_is` is !=,
  // `not var_above` is <=, `not var_below` is >=.
  Var_Is,
  Var_Above,
  Var_Below,
  // Where the ROUTE has got to. These are what make a rule location-aware, which is the one thing the
  // graph could do that the first cut of the rule list could not: the old wilds chart scanned for Water
  // Totems only at the Water pocket, because its scan chain hung off that waypoint.
  At_Stop,
  In_Section,
  Route_Done,
  // The lane you painted on the radar. Like Key_Pressed this one is about the person at the desk
  // rather than about the world - it is how a right-drag reaches the rule list.
  Lane_Painted,
  // WHERE THE CLIENT ITSELF IS, rather than where the character is. Every other condition above
  // assumes there IS a character; these two are what a behaviour that logs out and back in has to
  // steer by, because for most of that minute there is no player object and no world at all.
  In_World,
  Window_Open,
  // Which map you are standing on. The one honest answer to "has the zone finished changing", which
  // at_position cannot give: it compares x/z only, so a dungeon can sit on top of a town coordinate.
  On_Map,
}

// --- definitions ----------------------------------------------------------------------------

// `name` is the SPELLING - what you type, what the .bhv file holds, what `script show` prints. `title`
// is what a human reads on a node, and `cat` is what colours it. The two are deliberately separate:
// the machine surfaces must stay stable and greppable, and the readable surfaces must not be forced to
// inherit snake_case from them. An empty title falls back to a prettified name (see block_title), so a
// newly added block is never unreadable, only unpolished.
Action_Def :: struct {
  kind:   Script_Action_Kind,
  name:   string,
  title:  string,
  cat:    Block_Cat,
  params: []Param_Spec,
  blurb:  string,
  // Can this block's start or poll ever report .Failed? Declared rather than derived, because the
  // linter is the consumer and it has no way to ask a proc what it might return. What it buys: "this
  // node can fail and its fail wire goes nowhere, so the run will end here" - the single most common
  // way an authored chart stops somewhere its author did not expect. Keep it honest when adding a
  // block: a false `false` turns the warning off for the one node that needed it.
  can_fail: bool,
  // WHICH SETTINGS THIS BLOCK CONSULTS. Declared here for the same reason `can_fail` is - the consumer
  // (the settings page, and `settings <name>`) cannot ask a proc which globals it read.
  //
  // Unlike can_fail this one is CHECKED rather than trusted: setting_num/setting_on assert that the
  // executing block declared the id they were handed, so a block that starts reading a knob and forgets
  // to say so fails loudly under `script selftest` instead of quietly making the page wrong. See the
  // header of settings.odin. Include a setting the block reads INDIRECTLY through the picker ladder -
  // `kill` does not read density_min_gain itself, but choosing its target is what spends it, and "which
  // actions does this option affect" has to answer with blocks a person recognises.
  reads: bit_set[Setting_Id],
  // Is there code behind this block AT ALL? Static, unlike `avail` - which answers the dynamic "can it
  // run right now" (attached? findmove pinned? game window up?). The two used to be one field and that
  // conflation is why the editor refused to PLACE a block while detached: readiness is a property of
  // this moment, implementedness is a property of the tool. Authoring is gated on this and nothing
  // else - a block that merely needs an attach or a pin is placeable, drawn dimmed with its reason,
  // and still refused by script_check_avail when the run starts.
  not_built:     bool,
  not_built_why: string, // what recon would unblock it; only read when not_built
  avail:  proc(session: ^Session) -> (ok: bool, why: string), // nil = always available
  start:  proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status,
  poll:   proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status, // nil = start's verdict is final
  exit:   proc(ctx: ^Behaviour_Context, step: ^Script_Step),                // nil = nothing to undo
}

Event_Def :: struct {
  kind:   Script_Event_Kind,
  name:   string,
  // Phrased as a STATEMENT ("Target died", "Bag is full"), because the same string has to work as a
  // branch's question with a "?" appended and as a while/wait_for's condition without one.
  title:  string,
  cat:    Block_Cat,
  params: []Param_Spec,
  blurb:  string,
  reads:  bit_set[Setting_Id], // see Action_Def.reads - same field, same check
  not_built:     bool,   // see Action_Def.not_built - same split, same reason
  not_built_why: string,
  avail:  proc(session: ^Session) -> (ok: bool, why: string),
  arm:    proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State), // nil = stateless
  fired:  proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool,
}

// --- param spec tables ----------------------------------------------------------------------

// PARAMETER TABLES. One per block wherever the block would want to SAY something different about
// "the same" argument, shared only where the sentence is genuinely identical. A radius is not a
// radius: `no_mob_in_range`'s is the emptiness you are waiting for, `player_near`'s is how close
// somebody may come, and `aggro`'s is a cap on how far away a monster may notice you from. A shared
// table can carry a shared `name` honestly but not a shared `help`, and the options panel is nothing
// but those help lines - so the tables split along the sentence, not along the type.
//
// Every ladder tunable is OPTIONAL with def = 0 meaning "use the configured value" (attack_range,
// melee_range, density_min_gain, ...). A chart therefore stays correct when you retune from the CLI,
// and only states a number when it deliberately wants to differ. Every one of them says so in `help`,
// because a bare 0 in the options panel otherwise reads as "disabled".

@(rodata)
PARAMS_WAIT := [?]Param_Spec {
  {
    name = "seconds", kind = .Duration, title = "Seconds", max_value = 600,
    help = "How long to stand still here before the chart moves on.",
  },
}

@(rodata)
PARAMS_VAR := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which variable to write - the bare name, NOT @name. The REPL's own 'var' command reads and writes the same store.",
  },
  {
    name = "value", kind = .Str, title = "Value",
    help = "What to store in it. Anything; a number can then be compared and added to. @name works here, so one variable can be copied into another.",
  },
}

@(rodata)
PARAMS_ADD := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which counter to add to - the bare name, NOT @name. It is created at 0 the first time, so you need not set it up.",
  },
  {
    name = "delta", kind = .Num, optional = true, def = 1, title = "Amount",
    help = "How much to add each time this runs. Negative counts down.",
  },
}

// What `read_value` can pull out of the running game. ONE block with a list rather than a block per
// reading: they differ only in which four lines of RPM run, and thirteen near-identical rows would
// bury the palette for no gain. The list is also the honest statement of what the tool can see.
//
// A `_position` reads as "x,z", which is exactly what a Coord argument takes - so
// `read_value spot player_position` then `walk_to @spot` is the round trip, and neither end had to
// learn a position TYPE. `_percent` is 0-100 so it can be compared with var_above/var_below directly.
// A constant rather than an @(rodata) variable, so it can be named inside PARAMS_READ_VALUE below -
// a rodata initializer has to be constant, and a slice OF one is not.
READ_VALUE_SOURCES :: []string {
  "player_position",
  "player_hp",
  "player_hp_max",
  "player_hp_percent",
  "target_name",
  "target_position",
  "target_hp",
  "target_hp_max",
  "target_hp_percent",
  "target_distance",
  "penya",
  "inventory_used",
  "inventory_free",
}

@(rodata)
PARAMS_READ_VALUE := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which variable to write it into - the bare name, NOT @name. Read a position into one and a later 'Walk to a spot' can take @name instead of numbers, which is what makes a chart work anywhere rather than only where it was written.",
  },
  {
    name = "source", kind = .Choice, title = "What to read", choices = READ_VALUE_SOURCES,
    help = "Which reading to store. The target ones mean the monster you currently have selected, and the block fails when there is nothing selected. A position is stored as x,z; a percent as 0-100.",
  },
}

@(rodata)
PARAMS_WAIT_RANDOM := [?]Param_Spec {
  {
    name = "min", kind = .Duration, title = "Shortest", max_value = 600,
    help = "Lower bound of the pause, in seconds.",
  },
  {
    name = "max", kind = .Duration, title = "Longest", max_value = 600,
    help = "Upper bound of the pause, in seconds. The actual wait is rolled once, on entry.",
  },
}

// --- targeting ladder ---

@(rodata)
PARAMS_SCAN_NAMES := [?]Param_Spec {
  {
    name = "names", kind = .Names, optional = true, title = "Monster names",
    help = "Comma-separated list to collect. Leave empty to collect every monster nearby.",
  },
}

@(rodata)
PARAMS_TARGET_NAMES := [?]Param_Spec {
  {
    name = "names", kind = .Names, optional = true, title = "Monster names",
    help = "Comma-separated list; the nearest match is selected. Leave empty for any monster.",
  },
}

@(rodata)
PARAMS_FARM_NAMES := [?]Param_Spec {
  {
    name = "names", kind = .Names, optional = true, title = "Monster names",
    help = "Comma-separated list the auto-brain restricts itself to. Leave empty for any monster.",
  },
}

@(rodata)
PARAMS_MELEE_RANGE := [?]Param_Spec {
  {
    name = "range", kind = .Num, optional = true, def = 0, unit = "u", title = "Melee reach", max_value = 100,
    help = "How close counts as already on top of you, in world units. 0 uses the configured melee_range.",
  },
}

@(rodata)
PARAMS_IN_RANGE := [?]Param_Spec {
  {
    name = "range", kind = .Num, optional = true, def = 0, unit = "u", title = "Reach", max_value = 100,
    help = "Only consider monsters this close, so the rung never proposes a walk. 0 uses the configured attack_range.",
  },
}

@(rodata)
PARAMS_DENSITY := [?]Param_Spec {
  {
    name = "min_gain", kind = .Num, optional = true, def = 0, title = "Minimum gain", max_value = 20,
    help = "How many extra monsters a denser pack must be worth before leaving this one. 0 uses the configured density_min_gain.",
  },
  {
    name = "max_detour", kind = .Num, optional = true, def = 0, unit = "u", title = "Maximum detour", max_value = 500,
    help = "How far you are willing to walk for that denser pack, in world units. 0 uses the configured density_max_detour.",
  },
}

@(rodata)
PARAMS_APPROACH := [?]Param_Spec {
  {
    name = "max_range", kind = .Num, optional = true, def = 0, unit = "u", title = "Stop within", max_value = 200,
    help = "Walk until the monster is this close, in world units, hopping in stages. 0 means walk all the way in - to within melee reach.",
  },
  {
    name = "spread", kind = .Num, optional = true, def = 0, unit = "u", title = "Waypoint jitter", max_value = 50,
    help = "Random scatter added to each waypoint, in world units, so the path does not look machine-straight. 0 walks straight at it.",
  },
  {
    name = "sidestep", kind = .Num, optional = true, def = 0, unit = "bool", title = "Step around blocks",
    help = "On: never give up on a blocked monster, side-step around the obstacle instead. This is what hunt mode does.",
  },
}

@(rodata)
PARAMS_GRACE_OPT := [?]Param_Spec {
  {
    name = "grace", kind = .Duration, optional = true, def = 0, title = "Combat grace", max_value = 60,
    help = "Seconds to keep fighting a monster whose HP is still falling before the stuck watchdog may drop it. 0 uses the configured combat_watch grace.",
  },
}

@(rodata)
PARAMS_REASON_OPT := [?]Param_Spec {
  {
    name = "reason", kind = .Str, optional = true, title = "Reason",
    help = "Free text shown in the log and the step trace, so a blacklisting says why it happened.",
  },
}

// --- movement ---

@(rodata)
PARAMS_WALK_TO := [?]Param_Spec {
  {
    name = "x,z", kind = .Coord, title = "Destination",
    help = "The world point to walk to. Here fills in where you are standing right now.",
  },
}

@(rodata)
PARAMS_JUMP_TO := [?]Param_Spec {
  {
    name = "x,z", kind = .Coord, title = "Direction",
    help = "The world point to face and jump towards. Here fills in where you are standing right now.",
  },
}

// RELATIVE coords. `unit = "rel"` is a rendering hint, exactly like "bool" on a numeric flag: it tells
// the node editor this Coord is an OFFSET, so it drops the "Here" button (pasting your absolute position
// into an offset field is nonsense) and labels the axes with a sign.
//
// The point of these two blocks: a chart written with absolute waypoints only works in the spot it was
// authored, and a chart written with offsets works anywhere. Chain them and the offsets are CHORDS - each
// leg starts where the last one ended - so N legs whose vectors sum to zero trace a closed shape around
// wherever you happened to be standing. That is what makes a patrol loop portable.

PARAMS_WALK_BY := [?]Param_Spec {
  {
    name = "dx,dz", kind = .Coord, unit = "rel", title = "Offset from here",
    help = "How far to walk, in world units, measured from where you are standing when this block starts - not an absolute point. Chain several and each leg starts where the last ended.",
  },
}

@(rodata)
PARAMS_JUMP_BY := [?]Param_Spec {
  {
    name = "dx,dz", kind = .Coord, unit = "rel", title = "Offset from here",
    help = "Which way to face and jump, as an offset from where you are standing when this block starts. Only the direction matters, not the distance.",
  },
}

@(rodata)
PARAMS_SWEEP_TO := [?]Param_Spec {
  {
    name = "x,z", kind = .Coord, title = "Lane end",
    help = "The far end of the lane to paint and clear. Here fills in where you are standing right now.",
  },
}

// --- system ---

@(rodata)
PARAMS_RUN_CMD := [?]Param_Spec {
  {
    name = "text", kind = .Str, title = "Command line",
    help = "Any line you could type at the memscan prompt, run exactly as typed.",
  },
}

// Slots: strs[0]=name, nums[0]=timeout. The timeout is per WAIT rather than for the interaction as a
// whole, because what it is really guarding is one server round trip, and an interaction with six waits
// in it is not six times more suspicious than one with a single wait.
@(rodata)
PARAMS_NPC_RUN := [?]Param_Spec {
  {
    name = "name", kind = .Interaction_Name, title = "Interaction",
    help = "Which recorded interaction to replay - one of the names 'wnd interactions' lists.",
  },
  {
    name = "timeout", kind = .Duration, optional = true, def = 0, max_value = 60, title = "Wait timeout",
    help = "How long each wait step gives the client before the step fails. 0 uses the built-in 5s.",
  },
}

// Every argument is optional, so a bare `alert` written before these existed still parses and still
// means something sensible. Slots: strs[0]=message, strs[1]=severity, nums[0]=seconds, nums[1]=beep -
// the two storage classes count separately, see param_slots.
@(rodata)
PARAMS_ALERT := [?]Param_Spec {
  {
    name = "message", kind = .Str, optional = true, title = "Message",
    help = "What the banner says - @name is filled in, so 'HP at @hp%' reads the variable. Leave it blank for the border alone, which is the quieter option when the chart itself is the explanation.",
  },
  {
    name = "severity", kind = .Choice, optional = true, title = "Severity", choices = ALERT_SEVERITY_NAMES,
    help = "How loud it looks: info is blue and faint, warn amber, danger red and heaviest. All three move the same way - only the weight changes. Blank means warn.",
  },
  {
    name = "seconds", kind = .Duration, optional = true, def = ALERT_DEFAULT_SECONDS, max_value = 600, title = "Seconds",
    help = "How long it stays up before fading. 0 leaves it up until a 'Clear the alert' block takes it down, which is what you want for something you must acknowledge.",
  },
  {
    name = "beep", kind = .Num, optional = true, unit = "bool", max_value = 1, title = "Beep",
    help = "Also sound the system beep. Off by default; worth turning on for the ones that matter, because it is the only half that still works with the radar window closed.",
  },
}

@(rodata)
PARAMS_KEY := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Key",
    help = "The game hotkey to press, such as F1 or 1. The game window does not need to be focused.",
  },
}

// key_down / key_up take the same argument as press_key, but the help has to say something different
// about it: one describes a tap, the others describe half of a hold that outlives the block.
@(rodata)
PARAMS_KEY_DOWN := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Key",
    help = "The key to push down and leave down, such as W or space. It stays down until a 'Release a held key' block lets go of it, or the run ends.",
  },
}

@(rodata)
PARAMS_KEY_UP := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Key",
    help = "The key to let go of. Releasing one that was never held does nothing.",
  },
}

// The listening half, and the one key argument that means a key on YOUR keyboard rather than one the
// tool sends to the game. Same corpus, opposite direction, so the help has to say which way it points.
@(rodata)
PARAMS_KEY_PRESSED := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Key to watch",
    help = "The key YOU press to trigger this, such as F8. Read straight off the keyboard, so it works whichever window is focused - which also means the game sees it too, so pick one the game does not use.",
  },
}

@(rodata)
PARAMS_SAY := [?]Param_Spec {
  {
    name = "text", kind = .Str, title = "Message",
    help = "The line to write in chat.",
  },
}

@(rodata)
PARAMS_WHISPER := [?]Param_Spec {
  {
    name = "who", kind = .Str, title = "Player",
    help = "Exact character name to whisper.",
  },
  {
    name = "text", kind = .Str, title = "Message",
    help = "The line to send them.",
  },
}

@(rodata)
PARAMS_NPC_NAME := [?]Param_Spec {
  {
    name = "name", kind = .Str, title = "NPC name",
    help = "Exact name of the NPC to open dialogue with.",
  },
}

@(rodata)
PARAMS_NPC_MENU := [?]Param_Spec {
  {
    name = "n", kind = .Num, title = "Option number", min_value = 1, max_value = 20,
    help = "Which entry of the open NPC menu to choose, counting from 1 at the top.",
  },
}

@(rodata)
PARAMS_PATH_NAME := [?]Param_Spec {
  {
    name = "name", kind = .Str, title = "Path name",
    help = "What to save the recorded path as, or which saved path to replay.",
  },
}

// --- events ---

@(rodata)
PARAMS_KILLS := [?]Param_Spec {
  {
    name = "n", kind = .Num, title = "Kill count", min_value = 1, max_value = 5000,
    help = "How many kills have to happen after this point in the chart before the condition holds.",
  },
}

@(rodata)
PARAMS_KILLS_OF := [?]Param_Spec {
  {
    name = "name", kind = .Mob, title = "Monster name",
    help = "Exact species name, spelled the way the game shows it.",
  },
  {
    name = "n", kind = .Num, title = "Kill count", min_value = 1, max_value = 5000,
    help = "How many of that species have to die since the run started.",
  },
}

// The one Duration that is NOT seconds - hence the explicit unit.
@(rodata)
PARAMS_MINUTES := [?]Param_Spec {
  {
    name = "minutes", kind = .Duration, unit = "min", title = "Minutes", max_value = 720,
    help = "How long has to pass after this point in the chart before the condition holds.",
  },
}

@(rodata)
PARAMS_PENYA := [?]Param_Spec {
  {
    name = "n", kind = .Num, title = "Penya", max_value = 1e9,
    help = "The balance to wait for. Holds once your penya has reached this number.",
  },
}

@(rodata)
PARAMS_MOB_RANGE := [?]Param_Spec {
  {
    // OPTIONAL, because the help sentence beside it says empty is a legitimate value - "any monster".
    // The two disagreed until a rule's WHEN started going through lint_arguments, which then reported
    // the built-in `sweep` behaviour as having an unfilled required field. The block was right and the
    // spec was wrong.
    name = "names", kind = .Names, optional = true, title = "Monster names",
    help = "Comma-separated list to look for. Leave empty to accept any monster.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 0, unit = "u", title = "Radius", max_value = 500,
    help = "How far around you to look, in world units. 0 uses the configured attack_range.",
  },
}

@(rodata)
PARAMS_CLEAR_RADIUS := [?]Param_Spec {
  {
    name = "radius", kind = .Num, unit = "u", title = "Radius", max_value = 500,
    help = "How large a circle around you has to be empty of monsters, in world units.",
  },
}

@(rodata)
PARAMS_AGGRO_RADIUS := [?]Param_Spec {
  {
    name = "radius", kind = .Num, optional = true, def = 0, unit = "u", title = "Radius", max_value = 500,
    help = "Only count monsters coming for you from within this distance. 0 counts them at any distance.",
  },
  {
    name = "count", kind = .Num, optional = true, def = 0, title = "How many", max_value = 200,
    help = "How many have to be coming for you before this holds. 0 and 1 both mean 'at least one', which is what this condition meant before the argument existed - so raising it is how an AoE farm asks 'is the pile big enough yet'.",
  },
}

@(rodata)
PARAMS_FREE_MOBS := [?]Param_Spec {
  {
    name = "n", kind = .Num, optional = true, def = 1, title = "How many", max_value = 200,
    help = "How many monsters that are NOT attacking you have to be in range before this holds.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 0, unit = "u", title = "Radius", max_value = 500,
    help = "Only count monsters within this distance. 0 counts them at any distance the scan reaches.",
  },
}

@(rodata)
PARAMS_PLAYER_RADIUS := [?]Param_Spec {
  {
    name = "radius", kind = .Num, unit = "u", title = "Radius", max_value = 500,
    help = "How close another player has to come, in world units.",
  },
}

@(rodata)
PARAMS_NAME_RADIUS := [?]Param_Spec {
  {
    name = "name", kind = .Str, title = "Player name",
    help = "Exact character name to watch for.",
  },
  {
    name = "radius", kind = .Num, unit = "u", title = "Radius", max_value = 500,
    help = "How close that player has to come, in world units.",
  },
}

@(rodata)
PARAMS_HP_PERCENT := [?]Param_Spec {
  {
    name = "percent", kind = .Percent, title = "HP threshold",
    help = "Holds while YOUR health is under this share of maximum.",
  },
}

@(rodata)
PARAMS_TARGET_HP_PERCENT := [?]Param_Spec {
  {
    name = "percent", kind = .Percent, title = "Target HP threshold",
    help = "Holds while the selected monster's health is under this share of maximum. It reads 0 when it dies.",
  },
}

@(rodata)
PARAMS_CHANCE := [?]Param_Spec {
  {
    name = "percent", kind = .Percent, title = "Odds",
    help = "How often this comes out true. Rolled fresh every single time the condition is asked.",
  },
}

@(rodata)
PARAMS_TARGET_RANGE := [?]Param_Spec {
  {
    name = "range", kind = .Num, optional = true, def = 0, unit = "u", title = "Range", max_value = 200,
    help = "How close the selected monster has to be, in world units. 0 uses the configured attack_range.",
  },
}

@(rodata)
PARAMS_AT_STOP := [?]Param_Spec {
  {
    name = "stop", kind = .Str, title = "Stop",
    help = "The name of a stop on this behaviour's route. Name one on the radar in W mode, or with 'waypoints rename'.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 8, unit = "u", title = "Radius", max_value = 500,
    help = "How close to that stop counts as being at it, in world units.",
  },
}

@(rodata)
PARAMS_SECTION := [?]Param_Spec {
  {
    name = "section", kind = .Str, title = "Section",
    help = "The name of a section of this behaviour's route - a run of stops you grouped together with 'waypoints section'.",
  },
}

@(rodata)
PARAMS_COORD_RADIUS := [?]Param_Spec {
  {
    name = "x,z", kind = .Coord, title = "Spot",
    help = "The world point to test against. Here fills in where you are standing right now.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 10, unit = "u", title = "Radius", max_value = 500,
    help = "How close to that point counts as arrived, in world units.",
  },
}

// A window is named by a FRAGMENT of its title rather than by its id, which is the opposite of how the
// .npc format addresses a control - and deliberately. An id is what you need once you are inside a
// window and pressing the untitled button in it; a rule asking "is the login screen up" is asking about
// the window a person would point at, and the only handle a person has on that is what it says on it.
@(rodata)
PARAMS_MAP_ID := [?]Param_Spec {
  {
    name = "map", kind = .Num, title = "Map id", max_value = 100000,
    help = "CWorld's own map number - the same one a waypoint set records on its `map` line, and what `waypoints status` prints.",
  },
}

@(rodata)
PARAMS_WINDOW_TITLE := [?]Param_Spec {
  {
    name = "title", kind = .Str, title = "Window title",
    help = "Part of the window's title, matched ignoring case - 'Fast login' finds it. 'wnd tree' lists what is open right now.",
  },
}

// --- reading a variable ---

@(rodata)
PARAMS_VAR_IS := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which variable to look at. Write the bare name here, not @name.",
  },
  {
    name = "value", kind = .Str, title = "Equals",
    help = "What it has to hold. Text matches ignoring case; two numbers compare as numbers. @name works here, so one variable can be compared to another.",
  },
}

@(rodata)
PARAMS_VAR_ABOVE := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which counter to look at. Write the bare name here, not @name.",
  },
  {
    name = "n", kind = .Num, title = "Is more than",
    help = "The threshold it has to be strictly above. A variable that is unset, or that does not hold a number, counts as 0.",
  },
}

@(rodata)
PARAMS_VAR_BELOW := [?]Param_Spec {
  {
    name = "name", kind = .Var_Name, title = "Variable name",
    help = "Which counter to look at. Write the bare name here, not @name.",
  },
  {
    name = "n", kind = .Num, title = "Is less than",
    help = "The threshold it has to be strictly below. A variable that is unset, or that does not hold a number, counts as 0.",
  },
}


// --- the action catalog ---------------------------------------------------------------------
// Not @(rodata): the rows hold proc pointers and param slices, which aren't constant initializers,
// and the lookups below hand out ^Action_Def (so the array has to be addressable). Treat as
// read-only by convention - nothing mutates these after startup.

ACTIONS := [?]Action_Def {
  {
    kind = .Wait, name = "wait", title = "Wait", cat = .Timing, params = PARAMS_WAIT[:],
    blurb = "pause the script for N seconds",
    start = act_wait_start, poll = act_wait_poll,
  },
  {
    kind = .Var, name = "var", title = "Set a variable", cat = .Vars, params = PARAMS_VAR[:],
    blurb = "set a session variable (the same @name the REPL's 'var' command sets)",
    start = act_var_start,
  },
  {
    kind = .Add, name = "add", title = "Add to a variable", cat = .Vars, params = PARAMS_ADD[:],
    blurb = "add to a numeric variable (counters); creates it at 0 if unset",
    start = act_add_start,
  },
  {
    kind = .Read_Value, name = "read_value", title = "Read a value", cat = .Vars,
    params = PARAMS_READ_VALUE[:], can_fail = true,
    blurb = "store a live reading in a variable - where you are, the selected monster's name/HP/position/distance, your HP, penya, bag space",
    avail = avail_attached, start = act_read_value_start,
  },
  {
    kind = .Stop, name = "stop", title = "Stop the run", cat = .Flow, params = {},
    blurb = "end the run here (the script's Exit still runs, so anything in flight is torn down)",
    start = act_stop_start,
  },
  {
    kind = .Fail, name = "fail", title = "Fail on purpose", cat = .Flow, params = {}, can_fail = true,
    blurb = "fail on purpose - takes the fail edge if one is wired, else ends the run (authoring/tests)",
    start = act_fail_start,
  },
  {
    kind = .Wait_Random, name = "wait_random", title = "Wait a random moment", cat = .Timing, params = PARAMS_WAIT_RANDOM[:],
    blurb = "pause for a random time between min and max seconds (the human-hesitation delay)",
    start = act_wait_random_start, poll = act_wait_random_poll,
  },

  // --- the targeting ladder ---------------------------------------------------------------------
  {
    kind = .Kill, name = "kill", title = "Kill it", cat = .Combat, params = PARAMS_KILL[:], can_fail = true,
    blurb = "find a monster, walk to it and fight it until it is dead - the whole chain. Fails when there is nothing to kill or it cannot be reached",
    // The whole kill chain, so it reads nearly the whole catalog: it scans (density), runs the full
    // ladder (the two density gates, both ranges, the reach gate), walks in (reach gate, wander),
    // holds (preselect, stuck) and presses (cadence).
    reads = {
      .Attack_Range, .Melee_Range, .Attack_Rate_Ms, .Density, .Density_Min_Gain, .Density_Max_Detour,
      .Reach_Gate, .Stuck_Recovery, .Preselect, .Step_Spread,
    },
    avail = avail_moveto, start = act_kill_start, poll = act_kill_poll, exit = act_kill_exit,
  },
  {
    kind = .Aoe, name = "aoe", title = "Area attack", cat = .Combat, params = PARAMS_AOE[:], can_fail = true,
    blurb = "press one key for as long as anything is close enough to be caught by it - standing still, and optionally keeping one monster selected",
    // It stands still, so no walking or gating - it keeps the candidate list fresh, measures its own
    // radius off your reach, and presses on the cadence.
    reads = {.Attack_Range, .Attack_Rate_Ms, .Density},
    avail = avail_press_key, start = act_aoe_start, poll = act_aoe_poll, exit = act_aoe_exit,
  },
  {
    kind = .Aoe_Roam, name = "aoe_roam", title = "Roam and place zones", cat = .Combat, params = PARAMS_AOE_ROAM[:], can_fail = true,
    blurb = "walk to a monster the last ground zone did not cover, drop one zone there and move on - for an AoE that leaves a patch burning behind you",
    reads = {
      .Attack_Range, .Melee_Range, .Density, .Density_Min_Gain, .Density_Max_Detour, .Reach_Gate,
      .Step_Spread,
    },
    avail = avail_moveto, start = act_aoe_roam_start, poll = act_aoe_roam_poll, exit = act_aoe_roam_exit,
  },
  {
    kind = .Pull, name = "pull", title = "Pull a group", cat = .Combat, params = PARAMS_PULL[:], can_fail = true,
    blurb = "select the monster with the most NOT-yet-angry neighbours around it and cast one splash at it, to drag that whole group onto you. " +
    "Fails when there is nothing left to pull, which is how a rule list knows the collecting is done",
    reads = {
      .Attack_Range, .Melee_Range, .Density, .Density_Min_Gain, .Density_Max_Detour, .Reach_Gate,
      .Step_Spread,
    },
    avail = avail_moveto, start = act_pull_start, poll = act_pull_poll, exit = act_pull_exit,
  },
  {
    kind = .Patrol, name = "patrol", title = "Patrol a route", cat = .Move, params = PARAMS_PATROL[:], can_fail = true,
    blurb = "walk to the next stop of a saved route, then hand control back - so anything more urgent gets its turn between stops. " +
    "A stop is owed until it is REACHED: a blocked leg jumps, then steps around, and the route stops rather than skipping on",
    // The reach gate decides whether the collision oracle gets to pick which SIDE a blocked leg steps
    // around to (walk_step_side). Off means its readings are disowned on this map, so the side-steps
    // alternate blindly instead - still a recovery, just without an opinion behind it.
    reads = {.Reach_Gate},
    avail = avail_moveto, start = act_patrol_start, poll = act_patrol_poll, exit = act_patrol_exit,
  },
  {
    kind = .Route_Goto, name = "route_goto", title = "Send the route back", cat = .Move, params = PARAMS_ROUTE_GOTO[:], can_fail = true,
    blurb = "move the route CURSOR to a stop, without walking anywhere - the next patrol sets off for it. " +
    "How a rule says 'go round that pocket again until the thing I came for is dead'",
    avail = avail_attached, start = act_route_goto_start,
  },
  {
    kind = .Sweep_Lane, name = "sweep_lane", title = "Drive the lane", cat = .Move, params = {}, can_fail = true,
    blurb = "drive the painted lane: erase what you cover, hop forward once the circle is clear",
    avail = avail_attached, start = act_sweep_lane_start, poll = act_sweep_lane_poll, exit = act_sweep_lane_exit,
  },

  {
    kind = .Walk_To, name = "walk_to", title = "Walk to a spot", cat = .Move, params = PARAMS_WALK_TO[:], can_fail = true,
    blurb = "walk to a world point and wait until you arrive",
    avail = avail_moveto, start = act_walk_start, poll = act_walk_poll, exit = act_walk_exit,
  },
  {
    kind = .Walk_By, name = "walk_by", title = "Walk a bit further", cat = .Move, params = PARAMS_WALK_BY[:], can_fail = true,
    blurb = "walk an OFFSET from where you are standing, not to a fixed point - so the chart works anywhere in the world",
    avail = avail_moveto, start = act_walk_by_start, poll = act_walk_poll, exit = act_walk_exit,
  },
  {
    kind = .Jump, name = "jump", title = "Jump", cat = .Move, params = {}, can_fail = true,
    blurb = "jump once (the client's own jump guards all apply)",
    avail = avail_jump, start = act_jump_start,
  },
  {
    kind = .Jump_To, name = "jump_to", title = "Jump towards a spot", cat = .Move, params = PARAMS_JUMP_TO[:], can_fail = true,
    blurb = "face a world point, start walking there, and jump (a directional jump)",
    avail = avail_move_and_jump, start = act_jump_to_start,
  },
  {
    kind = .Jump_By, name = "jump_by", title = "Jump a bit further", cat = .Move, params = PARAMS_JUMP_BY[:], can_fail = true,
    blurb = "a directional jump, aimed by an OFFSET from where you are standing rather than at a fixed point",
    avail = avail_move_and_jump, start = act_jump_by_start,
  },
  {
    kind = .Target, name = "target", title = "Select nearest monster", cat = .Target, params = PARAMS_TARGET_NAMES[:], can_fail = true,
    blurb = "select the nearest matching monster (no names = any monster)",
    avail = avail_attached, start = act_target_start,
  },
  {
    kind = .Farm, name = "farm", title = "Hand over to auto", cat = .Combat, params = PARAMS_FARM_NAMES[:],
    blurb = "hand steering to the auto-brain and farm (pair it with 'until <event>')",
    avail = avail_attached, start = act_farm_start, poll = act_farm_poll, exit = act_farm_exit,
  },
  {
    kind = .Sweep_To, name = "sweep_to", title = "Sweep to a spot", cat = .Move, params = PARAMS_SWEEP_TO[:], can_fail = true,
    blurb = "paint a lane from here to a world point and clear it (turns the auto-brain on)",
    avail = avail_moveto, start = act_sweep_start, poll = act_sweep_poll, exit = act_sweep_exit,
  },
  {
    kind = .Alert, name = "alert", title = "Raise an alert", cat = .System, params = PARAMS_ALERT[:],
    blurb = "put a coloured border and a banner over the radar window - the way a chart says something you need to look at",
    start = act_alert_start,
  },
  {
    kind = .Alert_Clear, name = "alert_clear", title = "Clear the alert", cat = .System, params = {},
    blurb = "take the alert down early (it fades); pairs with an alert whose duration is 0",
    start = act_alert_clear_start,
  },
    {
    kind = .Pause, name = "pause", title = "Pause the run", cat = .Flow, params = {},
    blurb = "freeze the chart here until you press play again (the transport, or 'script resume')",
    avail = avail_attached, start = act_pause_start,
  },
  {
    kind = .Run_Cmd, name = "run", title = "Run a command", cat = .System, params = PARAMS_RUN_CMD[:],
    blurb = "run any REPL command line - the escape hatch that makes every existing feature scriptable",
    start = act_run_cmd_start,
  },
  {
    kind = .Npc_Run, name = "npc_run", title = "Talk to an NPC", cat = .System, params = PARAMS_NPC_RUN[:],
    can_fail = true,
    blurb = "replay a recorded NPC interaction - the menu entry, the buttons, the list rows and the waits between them (record one with 'wnd record')",
    avail = avail_npc_run, start = act_npc_run_start, poll = act_npc_run_poll, exit = act_npc_run_exit,
  },

  {
    kind = .Press_Key, name = "press_key", title = "Press a key", cat = .System, params = PARAMS_KEY[:], can_fail = true,
    blurb = "press a hotkey in the game (skill slot, potion, teleport item) - the game need not be focused",
    avail = avail_press_key, start = act_press_key_start, poll = act_press_key_poll, exit = act_press_key_exit,
  },
  {
    kind = .Key_Down, name = "key_down", title = "Hold a key down", cat = .System, params = PARAMS_KEY_DOWN[:], can_fail = true,
    blurb = "push a key down and LEAVE it down - for anything the client only does while the key is held (walking, hold-to-attack). Pair it with 'key_up'; the run releases it anyway when it ends",
    avail = avail_press_key, start = act_key_down_start,
  },
  {
    kind = .Key_Up, name = "key_up", title = "Release a held key", cat = .System, params = PARAMS_KEY_UP[:], can_fail = true,
    blurb = "let go of a key that 'key_down' is holding (releasing one that was never held does nothing)",
    avail = avail_press_key, start = act_key_up_start,
  },

}

// --- the event catalog -----------------------------------------------------------------------
// Not @(rodata), same reason as ACTIONS.

EVENTS := [?]Event_Def {
  {
    kind = .Always, name = "always", title = "Always", cat = .Flow, params = {},
    blurb = "always true (authoring + testing)",
    fired = ev_always,
  },
  {
    kind = .Never, name = "never", title = "Never", cat = .Flow, params = {},
    blurb = "never true (authoring + testing)",
    fired = ev_never,
  },
  {
    kind = .Kills, name = "kills", title = "Enough kills", cat = .Combat, params = PARAMS_KILLS[:],
    blurb = "N kills have happened since this point in the script",
    avail = avail_attached, arm = ev_kills_arm, fired = ev_kills,
  },
  {
    kind = .Kills_Of, name = "kills_of", title = "Enough of one kind", cat = .Combat, params = PARAMS_KILLS_OF[:],
    blurb = "N kills of one species since the run started (name must match exactly)",
    avail = avail_attached, arm = ev_kills_of_arm, fired = ev_kills_of,
  },
  {
    kind = .Elapsed, name = "elapsed", title = "Long enough", cat = .Timing, params = PARAMS_MINUTES[:],
    blurb = "N minutes have passed since this point in the script",
    fired = ev_elapsed,
  },
  {
    kind = .Inv_Full, name = "inv_full", title = "Bag is full", cat = .Sense, params = {},
    blurb = "the bag has no free slots",
    avail = avail_inv, fired = ev_inv_full,
  },
  {
    kind = .Penya_At, name = "penya_at", title = "Penya target hit", cat = .Sense, params = PARAMS_PENYA[:],
    blurb = "your penya balance has reached N",
    avail = avail_penya, fired = ev_penya_at,
  },
  {
    kind = .Mob_In_Range, name = "mob_in_range", title = "Monster in range", cat = .Sense, params = PARAMS_MOB_RANGE[:],
    blurb = "a matching monster is within <radius> (0 = your attack_range)",
    reads = {.Attack_Range}, avail = avail_movers, fired = ev_mob_in_range,
  },
  {
    kind = .No_Mob_In_Range, name = "no_mob_in_range", title = "Spot is clear", cat = .Sense, params = PARAMS_CLEAR_RADIUS[:],
    blurb = "NO monster is within <radius> - the spot is cleared out",
    reads = {.Attack_Range}, avail = avail_movers, fired = ev_no_mob_in_range,
  },
  {
    kind = .Aggro, name = "aggro", title = "Something wants me", cat = .Sense, params = PARAMS_AGGRO_RADIUS[:],
    blurb = "<count> or more monsters are coming for YOU (their m_idDest is your objid). No count means at least one",
    avail = avail_aggro, fired = ev_aggro,
  },
  {
    kind = .Free_Mobs, name = "free_mobs", title = "Monsters not on me", cat = .Sense, params = PARAMS_FREE_MOBS[:],
    blurb = "<n> or more monsters within <radius> are NOT attacking you - there is still something left to collect",
    avail = avail_aggro, fired = ev_free_mobs,
  },
  {
    kind = .Player_Near, name = "player_near", title = "Player nearby", cat = .Sense, params = PARAMS_PLAYER_RADIUS[:],
    blurb = "another PLAYER is within <radius> (the peace-out trigger)",
    avail = avail_players, fired = ev_player_near,
  },
  {
    kind = .Player_Named_Near, name = "player_named_near", title = "That player is nearby", cat = .Sense, params = PARAMS_NAME_RADIUS[:],
    blurb = "a player with that exact name is within <radius>",
    avail = avail_players, fired = ev_player_named_near,
  },
  {
    kind = .Hp_Below, name = "hp_below", title = "My HP is low", cat = .Sense, params = PARAMS_HP_PERCENT[:],
    blurb = "your HP has dropped below <percent> of maximum",
    avail = avail_hp, fired = ev_hp_below,
  },
  {
    kind = .Target_Hp_Below, name = "target_hp_below", title = "Target HP is low", cat = .Combat, params = PARAMS_TARGET_HP_PERCENT[:],
    blurb = "the SELECTED mob's HP is below <percent> (0 = it died / stopped being selectable)",
    avail = avail_hp, fired = ev_target_hp_below,
  },
  {
    kind = .At_Position, name = "at_position", title = "I'm at the spot", cat = .Sense, params = PARAMS_COORD_RADIUS[:],
    blurb = "you are within <radius> of that world point - the teleport / zone-change confirmation",
    avail = avail_attached, fired = ev_at_position,
  },
  {
    kind = .At_Stop, name = "at_stop", title = "I'm at a stop", cat = .Move, params = PARAMS_AT_STOP[:],
    blurb = "you are within <radius> of the route stop with that name - how a rule fires at one PLACE on a route rather than everywhere along it",
    avail = avail_attached, fired = ev_at_stop,
  },
  {
    kind = .In_Section, name = "in_section", title = "I'm in a section", cat = .Move, params = PARAMS_SECTION[:],
    blurb = "the stop the route is walking to belongs to that section - true for the whole run of stops, where 'at_stop' is true only near one",
    avail = avail_attached, fired = ev_in_section,
  },
  {
    kind = .Route_Done, name = "route_done", title = "Route finished", cat = .Move, params = {},
    blurb = "a route set to run ONCE has been walked to its last stop ('WHEN route finished DO stop' is how a dungeon run ends)",
    avail = avail_attached, fired = ev_route_done,
  },
  {
    kind = .Lane_Painted, name = "lane_painted", title = "A lane is painted", cat = .Move, params = {},
    blurb = "you have painted a lane on the radar (right-drag the attack-range ring) and it has not been swept yet - " +
    "pair it with 'sweep_lane' to drive it, or with 'mob_in_range' to clear the circle you are standing in first",
    avail = avail_attached, fired = ev_lane_painted,
  },
  {
    kind = .In_World, name = "in_world", title = "In the world", cat = .Sense, params = {},
    blurb = "you are standing in the world with a drawable character - false at the login screen and for the whole of a loading screen, " +
    "which is what a behaviour that logs out and back in waits on ('not in_world' is 'the world is gone')",
    avail = avail_attached, fired = ev_in_world,
  },
  {
    kind = .Window_Open, name = "window_open", title = "A window is open", cat = .Sense, params = PARAMS_WINDOW_TITLE[:],
    blurb = "one of the client's own windows whose title contains this text is on screen - how a rule waits for a dialog " +
    "instead of guessing at a sleep ('wnd tree' lists what is open)",
    avail = avail_window_tree, fired = ev_window_open,
  },
  {
    kind = .On_Map, name = "on_map", title = "On a map", cat = .Sense, params = PARAMS_MAP_ID[:],
    blurb = "you are standing on this map - what a zone change is really asking, and the only test a dungeon " +
    "cannot pass by sitting on top of a town's coordinates ('waypoints status' prints the map you are on)",
    avail = avail_attached, fired = ev_on_map,
  },
  {
    kind = .Pet_Active, name = "pet_active", title = "Pet is out", cat = .Sense, params = {},
    blurb = "your loot-collecting pet is summoned ('not pet_active' to check it needs calling out)",
    avail = avail_pet, fired = ev_pet_active,
  },
  {
    kind = .Focus_Lost, name = "focus_lost", title = "Nothing selected", cat = .Target, params = {},
    blurb = "nothing is selected right now (the target died, or was dropped)",
    avail = avail_attached, fired = ev_focus_lost,
  },
  {
    kind = .Focus_Live, name = "focus_live", title = "Something selected", cat = .Target, params = {},
    blurb = "something IS selected and still alive",
    avail = avail_attached, fired = ev_focus_live,
  },
  {
    kind = .Picked, name = "picked", title = "A rung picked one", cat = .Target, params = {},
    blurb = "a pick_* rung has chosen a monster this pass",
    fired = ev_picked,
  },
  {
    kind = .Target_Died, name = "target_died", title = "Target died", cat = .Combat, params = {},
    blurb = "the monster you picked actually DIED (not merely deselected) - the kill test",
    avail = avail_attached, fired = ev_target_died,
  },
  {
    kind = .Target_Reachable, name = "target_reachable", title = "Target is reachable", cat = .Target, params = {},
    blurb = "a straight walk to the selected monster is clear of terrain and props ('not' = something is in the way)",
    avail = avail_attached, fired = ev_target_reachable,
  },
  {
    kind = .Target_Within, name = "target_within", title = "Target in range", cat = .Target, params = PARAMS_TARGET_RANGE[:],
    blurb = "the selected monster is within <range> of you (0 = your attack_range)",
    reads = {.Attack_Range}, avail = avail_attached, fired = ev_target_within,
  },
  {
    kind = .Chance, name = "chance", title = "Coin flip", cat = .Timing, params = PARAMS_CHANCE[:],
    blurb = "a coin flip: true <percent> of the time it is asked (rolled fresh on every visit)",
    fired = ev_chance,
  },
  {
    kind = .Stuck, name = "stuck", title = "Walk got stuck", cat = .Move, params = {},
    blurb = "a walk stopped making progress (posted by walk_to before it gives up)",
    fired = ev_stuck,
  },
  {
    kind = .Key_Pressed, name = "key_pressed", title = "I press a key", cat = .System, params = PARAMS_KEY_PRESSED[:],
    blurb = "YOU are holding that key down - the hand-operated trigger. With 'once' the rule fires one time per press; with 'while' it runs for exactly as long as you hold it",
    fired = ev_key_pressed,
  },
  {
    kind = .Var_Is, name = "var_is", title = "Variable equals", cat = .Vars, params = PARAMS_VAR_IS[:],
    blurb = "a variable holds this value - the way a chart branches on something it set itself ('not' makes it 'differs from')",
    fired = ev_var_is,
  },
  {
    kind = .Var_Above, name = "var_above", title = "Variable is more than", cat = .Vars, params = PARAMS_VAR_ABOVE[:],
    blurb = "a numeric variable is above N ('not var_above' is 'at most N')",
    fired = ev_var_above,
  },
  {
    kind = .Var_Below, name = "var_below", title = "Variable is less than", cat = .Vars, params = PARAMS_VAR_BELOW[:],
    blurb = "a numeric variable is below N ('not var_below' is 'at least N')",
    fired = ev_var_below,
  },
}

// --- lookup ---------------------------------------------------------------------------------

action_def :: proc(kind: Script_Action_Kind) -> ^Action_Def {
  for &d in ACTIONS {
    if d.kind == kind {
      return &d
    }
  }
  return nil
}

action_def_by_name :: proc(name: string) -> ^Action_Def {
  for &d in ACTIONS {
    if d.name == name {
      return &d
    }
  }
  return nil
}

event_def :: proc(kind: Script_Event_Kind) -> ^Event_Def {
  for &d in EVENTS {
    if d.kind == kind {
      return &d
    }
  }
  return nil
}

event_def_by_name :: proc(name: string) -> ^Event_Def {
  for &d in EVENTS {
    if d.name == name {
      return &d
    }
  }
  return nil
}

// --- arguments --------------------------------------------------------------------------------
//
// EVERY string argument of every block goes through here, so `key_down @dir` and `scan_mobs @quarry`
// mean what they look like they mean.
//
// EXECUTION TIME, not load time. The whole point of a variable is that it differs between two visits to
// the same node, so the expansion has to happen where the argument is READ rather than where the step
// was parsed - which also means `script show` and the .bhv file keep the `@name` you wrote instead of
// freezing whatever it happened to hold when you saved.
//
// A MISS IS TRACED, NOT SWALLOWED. engine.expand_vars treats an unknown @name as a hard error precisely
// so `poke 0 @typo` cannot write to address 0; a block argument is gentler - there is nothing dangerous
// about a key name - but silence was the actual bug being fixed here. An unexpanded @name surfaces three
// layers away as "'@dir' isn't a key name", which reads like a typo in the key rather than a missing
// variable. So the raw text goes through (the block's own validation then refuses it, as before) and the
// trace says why.
//
// NUMERIC arguments are deliberately NOT interpolated: they are f64 slots on a POD payload with no text
// to hold an expression. `var_is` is how a variable reaches a numeric DECISION; `run` is the escape
// hatch for feeding one to a command. A .Coord is the ONE exception (script_coord below) - not as the
// first step of a general expression system, but because a place is the numeric value people actually
// need to name, and it is the only one with somewhere to put the text.
script_arg :: proc(ctx: ^Behaviour_Context, raw: string) -> string {
  if !strings.contains(raw, "@") {
    return raw // the common case, and expand_vars would hand it straight back anyway
  }
  out, ok, bad := engine.expand_vars(&ctx.session.eng, raw, context.temp_allocator)
  if !ok {
    script_trace(ctx.session, script_current_node(ctx), .Warn, "no variable named '%s' - '%s' used as-is", bad, raw)
    return raw
  }
  return out
}

// A .Coord argument, resolved. The literal in nums[] is the value unless the expression slot holds
// something, in which case that is expanded and parsed - `walk_to @spot`, where `spot` is a variable
// holding "6800,3300" (the store is text, so a position needs no new kind of variable; see
// engine/vars.odin, whose own example is exactly this).
//
// A miss FAILS the step rather than quietly walking to 0,0. That is the difference between this and a
// bad key name: an unresolved key does nothing, an unresolved destination sends the character across
// the map.
script_coord :: proc(ctx: ^Behaviour_Context, nums: [4]f64, strs: [2]string, spec: []Param_Spec, index: int) -> (x: f32, z: f32, ok: bool) {
  num_slot, str_slot := param_slots(spec, index)
  raw := strs[str_slot]
  if strings.trim_space(raw) == "" {
    return f32(nums[num_slot]), f32(nums[num_slot + 1]), true
  }
  text := script_arg(ctx, raw)
  v, vok := parse_vec2_literal(text)
  if !vok {
    script_trace(
      ctx.session,
      script_current_node(ctx),
      .Warn,
      "'%s' is not a position - expected x,z, got '%s'",
      raw,
      text,
    )
    return 0, 0, false
  }
  return v[0], v[1], true
}

// The two call shapes, so no block proc has to reach through action_def(..).params - which is a nil
// deref waiting for the one kind that ever loses its catalog row.
script_action_coord :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, index: int) -> (x: f32, z: f32, ok: bool) {
  def := action_def(step.action.kind)
  if def == nil {
    return 0, 0, false
  }
  return script_coord(ctx, step.action.nums, step.action.strs, def.params, index)
}

script_event_coord :: proc(ctx: ^Behaviour_Context, ev: Script_Event, index: int) -> (x: f32, z: f32, ok: bool) {
  def := event_def(ev.kind)
  if def == nil {
    return 0, 0, false
  }
  return script_coord(ctx, ev.nums, ev.strs, def.params, index)
}

// A variable NAME argument (`var`, `add`, `var_is`, ...). NOT expanded - `@dir` there would mean "the
// variable whose name is in dir", and indirection nobody asked for is worse than the mistake it would
// enable. What it does instead is strip a leading `@`, because that mistake is easy, silent and total:
// `var @dir D` creates a variable literally CALLED "@dir", which no @name can ever reference, so every
// later read of @dir misses and the chart dies somewhere else entirely. The linter flags it at authoring
// time; this is the runtime doing the obvious thing anyway.
script_var_name_of :: proc(raw: string) -> string {
  return strings.trim_left(strings.trim_space(raw), "@")
}

// The same, but says so. For ACTIONS only: an action runs once per visit, whereas a condition can be
// polled every 20ms and a trace row per poll would bury the ring it is meant to explain.
script_var_name :: proc(ctx: ^Behaviour_Context, raw: string) -> string {
  name := script_var_name_of(raw)
  if trimmed := strings.trim_space(raw); trimmed != name {
    script_trace(ctx.session, script_current_node(ctx), .Warn, "'%s' is a NAME, not a reference - using '%s'", trimmed, name)
  }
  return name
}

// A variable read as a number. An UNSET one reads as 0 rather than failing, which matches `add`'s "it is
// created at 0 the first time" - so `var_above kills 5` is simply false before anything has counted,
// instead of needing a set-it-up node ahead of the test.
@(private = "file")
script_var_number :: proc(ctx: ^Behaviour_Context, raw_name: string) -> f64 {
  if s, ok := engine.session_var_get(&ctx.session.eng, script_var_name_of(raw_name)); ok {
    if v, vok := strconv.parse_f64(strings.trim_space(s)); vok {
      return v
    }
  }
  return 0
}

// --- action implementations -------------------------------------------------------------------

act_wait_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  step.scratch.started_at = ctx.now
  return .Running
}

act_wait_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  if ctx.now - step.scratch.started_at >= script_secs_ns(step.action.nums[0]) {
    return .Done
  }
  return .Running
}

act_var_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_var_name(ctx, step.action.strs[0])
  // The VALUE is expanded, so `var previous @dir` copies one variable into another - which is how a
  // chart remembers what it was doing before it changed its mind.
  value := script_arg(ctx, step.action.strs[1])
  engine.session_var_set(&ctx.session.eng, name, value)
  script_trace(ctx.session, step.id, .Step, "%s = %s", name, value == "" ? "(unset)" : value)
  return .Done
}

// Pull one live reading out of the game and store it as text.
//
// There is no position TYPE and no number type anywhere in this: the store is text, a position is
// "x,z", a number is its digits. That is what lets `var`, the REPL, the .bhv file, var_above and a
// Coord argument all agree without any of them learning a new shape - and it is why reading the
// player's position and then walking back to it needs no machinery beyond this block.
//
// FAILS when the reading is not there (nothing selected, not attached), rather than storing a zero.
// A chart that wants to cope wires the fail edge; one that stored 0 for "no target" would compare
// happily against it and act on a number that means nothing.
act_read_value_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  name := script_var_name(ctx, step.action.strs[0])
  if name == "" {
    return .Failed
  }
  source := strings.to_lower(strings.trim_space(script_arg(ctx, step.action.strs[1])), context.temp_allocator)
  text, ok := script_read_value(ctx, source)
  if !ok {
    script_trace(ctx.session, step.id, .Warn, "could not read '%s' - nothing stored in %s", source, name)
    return .Failed
  }
  engine.session_var_set(&s.eng, name, text)
  script_trace(ctx.session, step.id, .Step, "%s = %s", name, text)
  return .Done
}

// One reading, as the text that goes in the variable. Split out so the whole list is readable in one
// screen and so a new source is one case rather than a new block.
@(private = "file")
script_read_value :: proc(ctx: ^Behaviour_Context, source: string) -> (text: string, ok: bool) {
  s := ctx.session
  // Y is deliberately never stored: every consumer re-derives the ground height live, because the
  // height of a spot is the client's business and a saved one goes stale the moment terrain does.
  position_text :: proc(p: [3]f32) -> string {
    return fmt.tprintf("%.1f,%.1f", p[0], p[2])
  }
  // maxHP is the field right after currentHP (see the hp_off note in flyff.odin).
  read_max_hp :: proc(s: ^Session, obj: uintptr) -> (i64, bool) {
    v, vok := engine.read_value(s.proc_info.handle, obj + uintptr(s.layout.hp_off + 4), .I32)
    if !vok {
      return 0, false
    }
    return i64(i32(engine.value_as_u64(.I32, v))), true
  }

  switch source {
  case "player_position":
    ppos, pok := read_player_pos(s)
    if !pok {
      return "", false
    }
    return position_text(ppos), true

  case "player_hp", "player_hp_max", "player_hp_percent":
    player := read_ptr_at(s.proc_info.handle, s.proc_info.base + s.layout.player_rva, engine.Value_Type.U32)
    if player == 0 {
      return "", false
    }
    return script_hp_text(s, player, source, read_max_hp)

  case "target_name":
    focus, fok := read_focus_ptr(s)
    if !fok || focus == 0 {
      return "", false
    }
    nm, nok := read_mover_name(s, focus)
    if !nok || nm == "" {
      return "", false
    }
    return nm, true

  case "target_position":
    focus, fok := read_focus_ptr(s)
    if !fok || focus == 0 {
      return "", false
    }
    tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off))
    if !tok {
      return "", false
    }
    return position_text(tpos), true

  case "target_hp", "target_hp_max", "target_hp_percent":
    focus, fok := read_focus_ptr(s)
    if !fok || focus == 0 {
      return "", false
    }
    return script_hp_text(s, focus, source, read_max_hp)

  case "target_distance":
    focus, fok := read_focus_ptr(s)
    if !fok || focus == 0 {
      return "", false
    }
    ppos, pok := read_player_pos(s)
    tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off))
    if !pok || !tok {
      return "", false
    }
    return script_number_text(f64(engine.dist_horizontal(ppos, tpos))), true

  case "penya":
    if !s.penya_seeded {
      return "", false // never read one - 0 here would read as "broke" rather than "unknown"
    }
    return script_number_text(f64(s.penya_last)), true

  case "inventory_used", "inventory_free":
    used, free, _, iok := read_inventory_counts(s)
    if !iok {
      return "", false
    }
    return script_number_text(f64(source == "inventory_used" ? used : free)), true
  }
  return "", false
}

// The HP family, shared by the player and the target because the three readings and the two failure
// modes are identical - only the object differs.
@(private = "file")
script_hp_text :: proc(
  s: ^Session,
  obj: uintptr,
  source: string,
  read_max_hp: proc(s: ^Session, obj: uintptr) -> (i64, bool),
) -> (text: string, ok: bool) {
  if strings.has_suffix(source, "_hp") {
    hp, hok := read_mob_hp(s, obj)
    if !hok {
      return "", false
    }
    return script_number_text(f64(hp)), true
  }
  maxhp, mok := read_max_hp(s, obj)
  if !mok || maxhp <= 0 {
    return "", false
  }
  if strings.has_suffix(source, "_hp_max") {
    return script_number_text(f64(maxhp)), true
  }
  hp, hok := read_mob_hp(s, obj)
  if !hok {
    return "", false
  }
  return script_number_text(f64(hp) * 100.0 / f64(maxhp)), true
}

// A number as a variable's text. Whole values lose the ".000" so a counter reads as a counter, and so
// `var_is kills 20` matches what `add` wrote.
script_number_text :: proc(v: f64) -> string {
  if v == f64(i64(v)) {
    return fmt.tprintf("%d", i64(v))
  }
  return fmt.tprintf("%.2f", v)
}

act_add_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_var_name(ctx, step.action.strs[0])
  cur := f64(0)
  if s, ok := engine.session_var_get(&ctx.session.eng, name); ok {
    if v, vok := strconv.parse_f64(strings.trim_space(s)); vok {
      cur = v
    }
  }
  cur += step.action.nums[0]
  txt := script_number_text(cur)
  engine.session_var_set(&ctx.session.eng, name, txt)
  script_trace(ctx.session, step.id, .Step, "%s = %s", name, txt)
  return .Done
}

act_stop_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  ctx.session.script.stop_requested = true
  return .Done
}

// The action counterpart of the `never` event: something that reliably fails, so a fail edge can be
// authored and tested without needing a block whose failure depends on the game.
act_fail_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return .Failed
}

act_wait_random_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  lo := script_secs_ns(min(step.action.nums[0], step.action.nums[1]))
  hi := script_secs_ns(max(step.action.nums[0], step.action.nums[1]))
  step.scratch.started_at = ctx.now
  // Rolled ONCE, on entry, and stored as an absolute deadline - re-rolling every poll would make the
  // delay the minimum of many draws instead of one uniform draw.
  step.scratch.deadline = ctx.now + lookalive_rand_ns(lo, hi)
  return .Running
}

act_wait_random_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return ctx.now >= step.scratch.deadline ? .Done : .Running
}

// ===========================================================================
// THE TARGETING LADDER
//
// `auto`'s pick used to be one call that ran the whole cascade. Here it is a CHAIN of nodes: one
// scan_mobs, then a pick_* block per rung of tc_pick_one, each wired to the next by its FAIL edge, and
// finally lock_target. That is the whole point of the migration - the priority order is the chart, so
// it can be rewired, and a rung can be dropped by deleting a node.
//
// THE COST MODEL, which is why scan is its own block: tc_collect_cands is a full writable-region scan
// and the watcher ticks every 20ms. It runs ONCE per pick cycle, on the existing background worker
// (scan_job) with no lock held, and every rung then scores the cached list - which is O(n) arithmetic.
// A rung that rescanned would put the whole enumeration back on the tick, which is exactly the stutter
// the background-scan fix removed.
//
// PRE-SELECT SURVIVES AS AN IMPLEMENTATION DETAIL, not a mode: hold_target kicks one background scan
// while you are fighting, anchored at the mob you are killing, so the scan_mobs after the kill finds a
// batch already waiting and completes in the same tick it started.
// ===========================================================================

// Optional per-block overrides. Zero means "use what's configured", so a chart stays correct when the
// numbers are retuned from the CLI and only names a value when it deliberately wants to differ.
@(private = "file")
Rung_Opts :: struct {
  melee, engage, min_gain, max_detour: f64,
}

// The context the rungs score against. Mirrors tc_finish_select's exactly - same ladder, same inputs.
//
// AN ENABLE IS NOT ALWAYS A PREFERENCE, and flattening the two is what broke `auto`. The rule that used
// to be written here - "every rung ENABLE is forced on, because in a chart the node's presence is the
// enable" - was true when each rung was its own pick_* node you placed deliberately. It is wrong for
// avoid_on, which is not a setting at all: it is a TRANSIENT one-shot flag, armed by auto_skip_blocked
// when a walk jams and meant to be spent on the very next pick. Forced true it never got spent, and
// since rung_avoid outranks the in-range rung and has no distance bound, one jam early in a session
// left the picker preferring a whole half of the field for the rest of the run - the "it targets a far
// mob instead of the ones in range" report. Pre-cutover this path was pre-select, which set
// avoid_on = FALSE outright for exactly this reason.
//
// So: sweep_on is genuinely forced (the block form is `in_range`, chosen by argument), and avoid_on
// reads the live flag like every other caller.
@(private = "file")
script_pick_ctx :: proc(ctx: ^Behaviour_Context, opts: Rung_Opts) -> (pick_context: Pick_Ctx, ok: bool) {
  s := ctx.session
  run := &s.script
  world, _, live_player, aok := tc_resolve_anchors(s)
  if !aok {
    return {}, false
  }
  melee, engage := pick_ranges(s)
  if opts.melee > 0 {
    melee = f32(opts.melee)
  }
  if opts.engage > 0 {
    engage = f32(opts.engage)
  }
  // step argument -> the behaviour -> your configuration, all three in one call. `opts.*` is the step's
  // own number and 0 there has always meant "as configured", which is the narrowest tier of exactly the
  // same ladder - see settings.odin.
  min_gain := int(setting_num(ctx, .Density_Min_Gain, opts.min_gain))
  max_detour := f32(setting_num(ctx, .Density_Max_Detour, opts.max_detour))
  pick_context = Pick_Ctx {
    // Rank from where the batch was MEASURED (the kill spot for a prefetched batch, the player for a
    // reactive one) but gate in-range on where the player actually stands. Same split as auto.
    player_pos         = run.cand_anchor,
    live_player        = live_player,
    world              = world,
    now                = ctx.now,
    name_filtered      = len(run.cand_names) > 0,
    require_fresh      = true,
    gate               = reach_gate_active(s),
    sweep_on           = false, // pick_in_range is the block form of the sweep short-circuit
    fence_on           = s.fence.active,
    avoid_on           = s.auto_avoid_on, // one-shot, NOT a setting - see the header above
    avoid_dir          = s.auto_avoid_dir,
    last_kill_set      = s.last_kill_set,
    last_kill_pos      = s.last_kill_pos,
    melee              = melee,
    engage             = engage,
    recent             = s.tc_recent[:],
    blocked            = s.auto_blocked[:],
    density_on         = setting_on(ctx, .Density),
    density            = run.cand_dens,
    min_gain           = min_gain,
    max_detour         = max_detour,
    cluster_committed  = s.cluster_committed,
    cluster_origin_pos = s.cluster_origin_pos,
  }
  return pick_context, true
}

// Every pick_* block is this, with a different rung. Failing (rather than succeeding with nothing) is
// what makes the ladder wireable: the fail edge IS "ask the next rung".
@(private = "file")
script_run_rung :: proc(ctx: ^Behaviour_Context, rung: Rung_Fn, opts := Rung_Opts{}) -> Step_Status {
  s := ctx.session
  run := &s.script
  if len(run.cands) == 0 {
    script_trace(s, 0, .Note, "pick: nothing scanned")
    return .Failed // nothing scanned, or the last scan found nothing
  }
  pick_context, ok := script_pick_ctx(ctx, opts)
  if !ok {
    script_trace(s, 0, .Note, "pick: could not read the player/world anchors")
    return .Failed
  }
  idx, stage := rung(s, run.cands[:], pick_context, nil)
  if idx < 0 {
    // WHY nothing was eligible. This is the line that turns "it noticed something and stopped" into a
    // sentence - the reasons were always computed by tc_cand_reason and always thrown away.
    census := tc_skip_census(s, pick_context, run.cands[:], nil)
    if why := tc_skip_census_text(census); why != "" {
      script_trace(s, 0, .Note, "pick: %d candidates, none eligible (%s)", len(run.cands), why)
    } else {
      script_trace(s, 0, .Note, "pick: %d candidates, all eligible but no rung claimed one", len(run.cands))
    }
    return .Failed
  }
  // WHICH RUNG WON. `stage` was set here and went nowhere, which is why "stay on pack" could not be
  // argued about: the tally on the status line is the old tdbg stage column, rebuilt against the rules.
  s.pick_stage_counts[stage] += 1
  script_trace(s, 0, .Note, "pick: %s (pack %d)", tc_stage_name(stage), idx < len(run.cand_dens) ? run.cand_dens[idx] : 0)
  c := run.cands[idx]
  run.pick = Script_Pick {
    set   = true,
    obj   = c.obj,
    pos   = c.pos,
    stage = stage,
    pack  = idx < len(run.cand_dens) ? run.cand_dens[idx] : 0,
  }
  return .Done
}

// --- scan_mobs --------------------------------------------------------------------------------

@(private = "file")
script_set_cand_names :: proc(run: ^Script_Run, spec: string) {
  for n in run.cand_names {
    delete(n)
  }
  clear(&run.cand_names)
  for n in parse_target_names(spec) {
    append(&run.cand_names, strings.clone(n))
  }
}

// Kick a background enumeration. False = the anchors are unreadable (not in-game, or the layout is
// unpinned), which is a real failure rather than "wait longer".
@(private = "file")
script_request_scan :: proc(ctx: ^Behaviour_Context) -> bool {
  s := ctx.session
  world, player, player_pos, ok := tc_resolve_anchors(s)
  if !ok {
    return false
  }
  tc_scan_request(s, s.script.cand_names[:], world, player, player_pos, false, 0)
  return true
}

// Take a published batch, if one is waiting. This is also how a batch prefetched by hold_target during
// the fight gets picked up, which is what makes the post-kill pick instant.
@(private = "file")
script_consume_batch :: proc(ctx: ^Behaviour_Context) -> bool {
  s := ctx.session
  run := &s.script
  if !s.scan_job.res_ready {
    return false
  }
  cands := s.scan_job.res_cands
  run.cand_anchor = s.scan_job.res_anchor
  s.scan_job.res_ready = false
  s.scan_job.res_cands = nil

  clear(&run.cands)
  append(&run.cands, ..cands[:])
  delete(cands)
  run.cand_at = ctx.now
  run.pick = {} // a new batch invalidates the previous pass's choice

  // Pack sizes for the cluster/density rungs - only when the feature is ON. It is O(n^2) over a list of
  // tens, so the cost is not the reason; the reason is that a sized density array is half of what those
  // rungs test, and computing one while the feature is off leaves the picker one missing check away
  // from steering by pack size without anyone asking it to.
  delete(run.cand_dens)
  run.cand_dens = nil
  if setting_on(ctx, .Density) && len(run.cands) > 0 {
    _, engage := pick_ranges(s)
    // context.allocator, NOT the default temp: this batch is read on later ticks, and behaviour_tick
    // free_all's the scratch arena temp points at every tick.
    run.cand_dens = compute_densities(run.cands[:], density_radius(engage), context.allocator)
  }
  return true
}

// --- the walk-stall watch -------------------------------------------------------------------------
//
// One answer to "is this walk going anywhere", shared by every block that writes a destination and
// waits. It exists because the old answer - the distance to the destination stopped dropping for 2.5s -
// is one measurement being asked to cover three different situations, and it is a poor fit for two
// of them:
//
//   JAMMED. Pressing into a rock. The character covers no ground whatsoever, and a walking character
//   covers ground constantly, so this needs nothing like 2.5 seconds to establish - and it is the one
//   that looks wrong from the outside. Nobody walks into a wall for five seconds.
//
//   ADRIFT. Sliding along that rock, or circling it. Ground is being covered, the destination is not
//   getting closer. Ambiguous - a legitimate detour looks the same for a moment - so this keeps the
//   full 2.5s window it always had.
//
//   DISARMED. Not blocked at all: the destination we wrote is not the one the client is walking any
//   more, because an attack re-pointed m_idDest at a mob or something cleared m_vDestPos. The old
//   watchdog counted this as an obstacle and spent recovery rungs on it. Re-issuing the destination
//   fixes it outright, and costs one memory read to tell apart from the case above.
//
// Splitting them is what sharpens the detector in both directions at once: the obvious case is called
// three times faster, and two classes of false positive stop reaching the recovery ladder at all.
Walk_Progress :: enum {
  Moving, // fine, or not yet judgeable
  Disarmed, // the client is not walking OUR destination - re-issue it, this is not an obstacle
  Jammed, // covering no ground with a destination armed - the fast verdict
  Adrift, // moving, but not closing on the destination - the old plateau
}

walk_stall_reason :: proc(progress: Walk_Progress) -> string {
  #partial switch progress {
  case .Jammed:
    return "pressing into something"
  case .Adrift:
    return "moving but not closing"
  }
  return "stalled"
}

// Sample the motion clock. Called once per poll by every block that walks, BEFORE any decision, so the
// clock reflects polls rather than wall time - see walk_samples.
//
// Measured against the last position we saw real movement from rather than against the previous poll:
// per-poll deltas are small enough that read jitter alone could keep re-arming the clock forever, which
// is the failure mode that makes a motion watchdog quietly never fire.
walk_motion_tick :: proc(sc: ^Step_Scratch, ppos: [3]f32, now: i64) {
  // A GAP MEANS THE STEP WAS NOT RUNNING. Whatever had control in the meantime moved the character, or
  // did not, and neither is evidence about a walk nobody was watching - so the observation starts over
  // from here rather than counting the interruption as time spent standing still.
  gap := sc.walk_ticked_at != 0 && now - sc.walk_ticked_at > WALK_OBSERVE_GAP_NS
  sc.walk_ticked_at = now
  if gap {
    sc.walk_motion_ref = ppos
    sc.walk_moved_at = now
    sc.walk_samples = 0
    return
  }
  if engine.dist_horizontal(ppos, sc.walk_motion_ref) >= WALK_MOTION_EPS {
    sc.walk_motion_ref = ppos
    sc.walk_moved_at = now
    sc.walk_samples = 0
    return
  }
  sc.walk_samples += 1
}

// Has the character covered no ground for <window>? <window> is the caller's, because what a stall
// costs differs: a route leg steps around one, an approach drops the mob.
walk_jammed :: proc(sc: ^Step_Scratch, now: i64, window: i64) -> bool {
  return(
    sc.walk_samples >= WALK_JAM_MIN_SAMPLES &&
    now - sc.walk_aimed_at >= WALK_AIM_GRACE_NS &&
    now - sc.walk_moved_at >= window \
  )
}

// Is the client still walking the destination we wrote? Three ways it is not: m_idDest points at an
// object again (an attack takes the mover over), m_vDestPos is the client's own empty sentinel (the
// walk was cleared), or it is simply somewhere else (another writer won).
//
// EVERY FAILURE PATH ANSWERS TRUE. A read that did not happen is not evidence that the walk was
// cancelled, and the cost of being wrong in that direction is a re-issued destination - the cost of
// being wrong in the other is a stall that is never diagnosed.
walk_dest_armed :: proc(session: ^Session, wp: [3]f32) -> bool {
  L := session.layout
  if L.destpos_off == 0 || L.iddest_off == 0 {
    return true // unpinned - and nothing wrote a destination either, so there is nothing to check
  }
  handle := session.proc_info.handle
  player := read_ptr_at(handle, session.proc_info.base + L.player_rva, engine.Value_Type.U32)
  if player == 0 {
    return true
  }
  iddest, iok := engine.read_value(handle, player + uintptr(L.iddest_off), .U32)
  if !iok {
    return true
  }
  if u32(engine.value_as_u64(.U32, iddest)) != 0xFFFFFFFF {
    return false // m_idDest is an object - the mover is chasing something, not walking our point
  }
  dest, dok := engine.read_vec3(handle, player + uintptr(L.destpos_off))
  if !dok {
    return true
  }
  if dest[0] == 0 && dest[2] == 0 {
    return false // the client's own IsEmptyDestPos sentinel: this mover has no destination
  }
  return engine.dist_horizontal(dest, wp) <= WALK_DEST_MATCH
}

// Arm the watch on a NEW destination - a fresh leg, or a side-step onto a different line. Both clocks
// restart, because a new direction deserves to be judged on its own: the character may well have been
// stuck solid a moment ago and that says nothing about this line.
//
// The caller writes the destination; this records what was aimed at. Keeping the two apart is what lets
// a block decide what to do about a refused write (fence, unresolved player) instead of having a
// watchdog swallow it.
walk_watch_arm :: proc(ctx: ^Behaviour_Context, sc: ^Step_Scratch, ppos: [3]f32, wp: [3]f32) {
  sc.wp = wp
  sc.best = engine.dist_horizontal(ppos, wp)
  sc.progress_at = ctx.now
  sc.walk_motion_ref = ppos
  sc.walk_moved_at = ctx.now
  sc.walk_samples = 0
  sc.walk_aimed_at = ctx.now
  sc.walk_nudges = 0
}

// Say it again: re-state the destination already being walked, for the .Disarmed case where something
// took the mover off it.
//
// IT TOUCHES NO CLOCK AT ALL, and that is the whole of its contract. Every clock here is evidence about
// the character, and re-issuing a destination is evidence about nothing - so a client that keeps
// dropping it, or takes it and still does not move, keeps accumulating exactly the evidence it should
// and is called JAMMED on schedule. The version of this that refreshed the aim grace could never reach
// a verdict at all: 200ms of rate limit against a 350ms grace is a watchdog that looks like it is
// working while it does nothing, which is precisely what the selftest caught it doing.
walk_watch_reaim :: proc(ctx: ^Behaviour_Context, sc: ^Step_Scratch, ppos: [3]f32) -> bool {
  if ctx.now - sc.walk_reaimed_at < WALK_REAIM_NS {
    return true // just did; the client gets a moment to act on it before being told again
  }
  sc.walk_reaimed_at = ctx.now
  if !write_dest_pos(ctx.session, ppos, sc.wp) {
    return false
  }
  remote_send_snapshot(ctx.session)
  return true
}

// The first rung of a recovery ladder: state the destination again and let the caller jump.
//
// A FULL RE-ARM, unlike the reaim above, and the difference is that a jump changes the situation - you
// land somewhere, quite possibly on top of the step you were pressed against - so the walk has earned
// another window to prove itself in. What it does not earn is another free rung: the nudge count is
// carried across the re-arm, and only real ground gained gives it back.
walk_watch_nudge :: proc(ctx: ^Behaviour_Context, sc: ^Step_Scratch, ppos: [3]f32) -> bool {
  if !write_dest_pos(ctx.session, ppos, sc.wp) {
    return false
  }
  remote_send_snapshot(ctx.session)
  spent := sc.walk_nudges + 1
  walk_watch_arm(ctx, sc, ppos, sc.wp)
  sc.walk_nudges = spent
  return true
}

// The verdict for one poll of a walk with somewhere specific to be. Order matters: the jam clock is
// asked before the destination read-back, so a client that keeps dropping a destination it will not
// walk still ends up JAMMED rather than re-armed every 200ms forever.
walk_watch_poll :: proc(ctx: ^Behaviour_Context, sc: ^Step_Scratch, ppos: [3]f32) -> Walk_Progress {
  walk_motion_tick(sc, ppos, ctx.now)
  d := engine.dist_horizontal(ppos, sc.wp)
  if d < sc.best - PROGRESS_EPS {
    sc.best = d
    sc.progress_at = ctx.now
    sc.walk_nudges = 0 // the free rung is re-earned by actually getting closer
    return .Moving
  }
  if walk_jammed(sc, ctx.now, WALK_JAM_NS) {
    return .Jammed
  }
  // Only asked of a character that has stopped moving, so a walk that is going fine never pays for it.
  if sc.walk_samples >= WALK_JAM_MIN_SAMPLES &&
     ctx.now - sc.walk_aimed_at >= WALK_AIM_GRACE_NS &&
     !walk_dest_armed(ctx.session, sc.wp) {
    return .Disarmed
  }
  if ctx.now - sc.progress_at >= STUCK_NS {
    return .Adrift
  }
  return .Moving
}

// Which way to step around an obstacle. The collision oracle already knows where the props are, so ASK
// it rather than alternating blindly - a wrong guess costs a whole rung, and the box we are pressed
// into is usually blocking one side and not the other.
//
// Falls back to alternating when the oracle has no opinion (both sides clear, both blocked, world
// unresolved) or when it is not trusted on this map - `reach off` is the user saying these props do not
// really block, and a side chosen from readings they have disowned is worse than a coin flip.
walk_step_side :: proc(ctx: ^Behaviour_Context, ppos: [3]f32, dest: [3]f32) -> bool {
  s := ctx.session
  flip := s.hunt_side_flip
  s.hunt_side_flip = !s.hunt_side_flip // alternate regardless, so the fallback never repeats a side
  if !setting_on(ctx, .Reach_Gate) {
    return flip
  }
  world, _, _, ok := tc_resolve_anchors(s)
  if !ok || world == 0 {
    return flip
  }
  left_clear := cand_reachable(s, world, ppos, hunt_sidestep_point(s, ppos, dest, true))
  right_clear := cand_reachable(s, world, ppos, hunt_sidestep_point(s, ppos, dest, false))
  if left_clear == right_clear {
    return flip
  }
  return left_clear
}

// The two clocks, as arithmetic. There is no headless way to watch a character fail to walk into a
// rock, so what can be proved is the thing that decides: given a sequence of positions and times, which
// verdict comes out and how soon.
//
// THE FALSE-POSITIVE CASES ARE THE POINT. A detector that fires is easy; one that fires only when it
// should is the whole job, and every guard below exists because without it the watch would call a stall
// on a character that was walking perfectly well.
walk_watch_selftest :: proc() {
  fmt.println("  --- the walk-stall watch ---")
  fails := 0

  // A session with the move fields unpinned, so walk_dest_armed is inert and the clocks are what is
  // under test. (An armed read needs a live client; the .Disarmed path is exercised in game.)
  session := Session{}
  ctx := Behaviour_Context {
    session = &session,
  }
  jam_called_at := i64(0) // what the wall case actually cost, for the PASS line
  tick :: proc(ctx: ^Behaviour_Context, sc: ^Step_Scratch, x: f32, elapsed_ms: i64) -> Walk_Progress {
    ctx.now += elapsed_ms * 1_000_000
    return walk_watch_poll(ctx, sc, {x, 0, 0})
  }

  // Walking normally: 100 units away, closing at a steady 12 u/s, sampled every 20ms. Nothing here may
  // ever return anything but Moving - if it can, the watch is unusable at any setting.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    x: f32 = 0
    for _ in 0 ..< 250 {
      x += 0.24 // 12 u/s at 20ms
      if got := tick(&ctx, &sc, x, 20); got != .Moving {
        fmt.eprintfln("  FAIL: a steady walk read as %v at %.1f units in", got, x)
        fails += 1
        break
      }
    }
  }

  // Pressed into a rock: the position never changes. Called JAMMED, and called quickly - well inside
  // the plateau, which is the entire reason this exists.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    verdict := Walk_Progress.Moving
    at := i64(0)
    for _ in 0 ..< 200 {
      verdict = tick(&ctx, &sc, 0, 20)
      if verdict != .Moving {
        at = ctx.now
        break
      }
    }
    jam_called_at = at
    if verdict != .Jammed {
      fmt.eprintfln("  FAIL: a character that never moved read as %v, wanted Jammed", verdict)
      fails += 1
    } else if at > WALK_JAM_NS + WALK_AIM_GRACE_NS + 100_000_000 {
      fmt.eprintfln("  FAIL: the jam took %.2fs to call - the point of it is that it is fast", f64(at) / 1e9)
      fails += 1
    } else if at < WALK_JAM_NS {
      fmt.eprintfln("  FAIL: the jam was called at %.2fs, before its own window - the guards are not holding", f64(at) / 1e9)
      fails += 1
    }
  }

  // Sliding along the rock: moving at a good pace, closing on nothing. NOT a jam - it is the ambiguous
  // case, and it keeps the full plateau it always had.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    verdict := Walk_Progress.Moving
    at := i64(0)
    for i in 0 ..< 300 {
      // Sideways: the destination is on the x axis, so travelling in z closes nothing. Fed as x=0 with
      // the reference moved instead would be cheating; this moves for real, off the line.
      sc.walk_motion_ref = {0, 0, 0}
      ctx.now += 20 * 1_000_000
      verdict = walk_watch_poll(&ctx, &sc, {0, 0, f32(i) * 0.24})
      if verdict != .Moving {
        at = ctx.now
        break
      }
    }
    if verdict != .Adrift {
      fmt.eprintfln("  FAIL: a character sliding sideways read as %v, wanted Adrift", verdict)
      fails += 1
    } else if at < STUCK_NS {
      fmt.eprintfln("  FAIL: the plateau was called at %.2fs, earlier than STUCK_NS - the ambiguous case must not be rushed", f64(at) / 1e9)
      fails += 1
    }
  }

  // THE GUARDS, one at a time.
  //
  // A leg that was not being polled has not been observed: 40 polls' worth of wall time in 3 polls is a
  // suspended step coming back, not a stall. (act_patrol_poll catches the long version of this with
  // PATROL_RESUME_GAP_NS; the sample floor is what covers the rest.)
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    verdict := Walk_Progress.Moving
    for _ in 0 ..< 3 {
      verdict = tick(&ctx, &sc, 0, 400)
    }
    if verdict != .Moving {
      fmt.eprintfln("  FAIL: three sparse polls read as %v - a step that was not running must not be judged", verdict)
      fails += 1
    }
  }
  // A SUSPENDED STEP COMING BACK. Half a window's worth of not moving, then a second of somebody else
  // having control, then a few more polls: the interruption is not evidence, so the count and the clock
  // both start again and nothing may be called. Without this every verb that walks would spend a
  // recovery rung - or drop a monster - on its first poll after each interruption.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    for _ in 0 ..< 30 {
      tick(&ctx, &sc, 0, 20)
    }
    verdict := tick(&ctx, &sc, 0, 1000) // a full second under somebody else's control
    for _ in 0 ..< 5 {
      verdict = tick(&ctx, &sc, 0, 20)
    }
    if verdict != .Moving {
      fmt.eprintfln("  FAIL: a step resumed after a suspension read as %v on its first polls back", verdict)
      fails += 1
    }
  }
  // Turning in place: a fresh destination is not walked on the tick it is written, so the grace has to
  // hold even at a full stop.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    verdict := Walk_Progress.Moving
    for ctx.now < WALK_AIM_GRACE_NS {
      verdict = tick(&ctx, &sc, 0, 20)
    }
    if verdict != .Moving {
      fmt.eprintfln("  FAIL: standing still inside the aim grace read as %v", verdict)
      fails += 1
    }
  }
  // A crawl is still movement. Half of WALK_MOTION_EPS every poll is nothing like walking speed, and it
  // must still never be a jam - being shoved along a wall by a mob body looks like this.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    x: f32 = 0
    verdict := Walk_Progress.Moving
    for _ in 0 ..< 100 {
      x += WALK_MOTION_EPS
      verdict = tick(&ctx, &sc, x, 20)
      if verdict == .Jammed {
        fmt.eprintfln("  FAIL: a crawl of %.2f units per poll read as a jam", WALK_MOTION_EPS)
        fails += 1
        break
      }
    }
  }
  // Re-aiming does NOT re-arm the motion clock. A client that keeps taking a destination and not
  // walking it would otherwise be nudged forever and never judged - the loop that makes a watchdog look
  // like it is working while it does nothing.
  {
    sc := Step_Scratch{}
    ctx.now = 0
    walk_watch_arm(&ctx, &sc, {0, 0, 0}, {100, 0, 0})
    verdict := Walk_Progress.Moving
    for _ in 0 ..< 200 {
      verdict = tick(&ctx, &sc, 0, 20)
      if verdict != .Moving {
        break
      }
      walk_watch_reaim(&ctx, &sc, {0, 0, 0}) // pretend a .Disarmed fix on every single poll
    }
    if verdict != .Jammed {
      fmt.eprintfln("  FAIL: a destination re-issued forever read as %v, wanted Jammed", verdict)
      fails += 1
    }
  }

  if fails == 0 {
    fmt.printfln(
      "  PASS: a steady walk is never flagged, a wall is JAMMED in %.2fs (the plateau alone took %.2fs), sliding sideways is ADRIFT on the full plateau, and neither sparse polls, a resumed step, the turn-in-place grace, a crawl, nor re-aiming forever can fake either verdict",
      f64(jam_called_at) / 1e9,
      f64(STUCK_NS) / 1e9,
    )
  }
}

// --- walking in, and holding on ------------------------------------------------------------------

@(private = "file")
script_grace_ns :: proc(session: ^Session, param: f64) -> i64 {
  g := param
  if g <= 0 {
    g = f64(FLYFF_COMBAT_GRACE)
  }
  return i64(g * 1_000_000_000)
}

// Walk to the picked mob before locking it, via jittered intermediate waypoints - the look-alive
// "don't teleport your attention onto things across the map" behaviour, now a node you can delete.
//
// THE BLOCK IS DONE WHEN THE TARGET IS WITHIN <stop_within>, and that is asked every tick rather than
// only when a waypoint is reached. It used to be asked in one place - after arriving at a hop - which
// gave two failures with the same cause:
//   - with max_range unset the FIRST hop ended the block, and a hop is only 40-60% of the way, so
//     "walk to it" stopped half way and reported success;
//   - with it set, a mob that kept moving was chased hop after hop with nothing bounding it, because
//     the only watchdog measured the current WAYPOINT and every new hop reset it. Perfect waypoint
//     progress, no progress at all. From the outside: it follows the mob around and never finishes.

// What an approach was asked for. Split out from the payload so the same walk can be driven by the
// `approach` block AND from inside the `kill` verb, whose own arguments mean something else.
Approach_Opts :: struct {
  stop_within: f32, // how close counts as arrived; 0 = walk all the way to melee reach
  spread:      f32, // waypoint jitter, so the path is not machine-straight
  sidestep:    bool, // never give up on a blocked monster - step around it instead (this is hunt)
}


approach_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, opts: Approach_Opts) -> Step_Status {
  s := ctx.session
  run := &s.script
  if !run.pick.set {
    return .Failed
  }
  ppos, pok := read_player_pos(s)
  if !pok {
    return .Failed
  }
  tpos, tok := engine.read_vec3(s.proc_info.handle, run.pick.obj + uintptr(s.layout.pos_off))
  if !tok {
    run.pick.set = false
    return .Failed
  }
  // Already close enough - nothing to walk. Self-guarding like this is what lets a chart put approach
  // on the path unconditionally: auto had to test the distance at the CALL site before deciding to
  // enter the approach at all.
  d := engine.dist_horizontal(ppos, tpos)
  if d <= approach_stop_within(opts.stop_within) {
    return .Done
  }
  step.scratch.obj = run.pick.obj
  step.scratch.target_best = d
  step.scratch.target_progress_at = ctx.now
  if !script_approach_hop(ctx, step, ppos, tpos, opts) {
    return .Failed
  }
  return .Running
}

// How close counts as arrived. ONE definition, used by start and by every poll - they disagreed
// before, which is how "0 walks the whole way" ended up meaning "0 walks half way".
approach_stop_within :: proc(within: f32) -> f32 {
  return within <= 0 ? LA_STEP_MIN_DIST : within
}

// Issue one leg of the walk and arm the waypoint watchdog against it. Shared by the first hop and
// every shrinking hop after it.
@(private = "file")
script_approach_hop :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, ppos, tpos: [3]f32, opts: Approach_Opts) -> bool {
  s := ctx.session
  stop_within := approach_stop_within(opts.stop_within)
  remaining := engine.dist_horizontal(ppos, tpos)
  // THE LAST LEG GOES STRAIGHT AT THE MOB. A hop covers 40-60% of what is left and then jitters
  // sideways by up to la_step_spread, so once the gap is comparable to that jitter the hops stop
  // closing it and start circling - the same "follows it around" symptom, arrived at from the other
  // direction. Above that distance the scenic route is the whole point and stays.
  wp: [3]f32
  if remaining <= max(stop_within * 2, LA_STEP_MIN_DIST) {
    wp = {tpos[0], ppos[1], tpos[2]}
  } else {
    wp = lookalive_step_point(s, ppos, tpos, opts.spread > 0 ? opts.spread : -1)
  }
  if !write_dest_pos(s, ppos, wp) {
    return false // fence-gated, or the move fields are unpinned
  }
  remote_send_snapshot(s) // broadcast, so other clients see a walk and not a teleport
  walk_watch_arm(ctx, &step.scratch, ppos, wp)
  return true
}


approach_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, opts: Approach_Opts) -> Step_Status {
  s := ctx.session
  run := &s.script
  obj := step.scratch.obj
  world, _, ppos, aok := tc_resolve_anchors(s)
  if !aok {
    return .Running // transient read failure; the walk continues client-side meanwhile
  }
  walk_motion_tick(&step.scratch, ppos, ctx.now) // once per poll, before anything decides anything
  // Still a live, selectable mob? Someone else may have killed it, or it despawned mid-walk.
  if !obj_is_selectable(s, obj, run.cand_names[:]) {
    run.pick.set = false
    return .Failed
  }
  tpos, tok := engine.read_vec3(s.proc_info.handle, obj + uintptr(s.layout.pos_off))
  if !tok || (s.fence.active && !fence_contains(s.fence, tpos[0], tpos[2])) {
    run.pick.set = false
    return .Failed // unreadable, or it drifted outside the geo-fence
  }
  stop_within := approach_stop_within(opts.stop_within)
  sidestep := opts.sidestep

  // ARE WE THERE YET - asked first, and asked of the TARGET. This is the block's actual exit
  // condition, so it cannot be buried at the end behind "did we reach the waypoint": a mob that walks
  // into range while we are still mid-hop has satisfied the block, and waiting for a stale waypoint
  // before noticing is how a completed approach kept walking.
  d_target := engine.dist_horizontal(ppos, tpos)
  if d_target <= stop_within {
    return .Done
  }

  // Progress watchdog against the TARGET, across hops. `best`/`progress_at` below watch the current
  // waypoint and are reset by every new hop, so on their own they can never see a chase that is going
  // nowhere - which is exactly what following a mob that moves as fast as you do looks like.
  if d_target < step.scratch.target_best - PROGRESS_EPS {
    step.scratch.target_best = d_target
    step.scratch.target_progress_at = ctx.now
  } else if ctx.now - step.scratch.target_progress_at >= APPROACH_CHASE_NS {
    if !sidestep {
      return .Failed // we are not gaining on it - the fail edge decides (normally skip_target)
    }
    // A sidestep chart said "never drop this one", so losing ground is a reason to try another line,
    // not a reason to stop. Re-arm the window so the next stall is judged on its own.
    step.scratch.target_best = d_target
    step.scratch.target_progress_at = ctx.now
    step.scratch.fails += 1
    if step.scratch.fails % HUNT_SIDESTEP_FLIP == 0 {
      s.hunt_side_flip = !s.hunt_side_flip
    }
    wp := hunt_sidestep_point(s, ppos, tpos, s.hunt_side_flip)
    if write_dest_pos(s, ppos, wp) {
      remote_send_snapshot(s)
      walk_watch_arm(ctx, &step.scratch, ppos, wp)
    }
    return .Running
  }

  // Progress watchdog against the CURRENT waypoint: if we stop closing on it while still far, the path
  // is blocked.
  d_wp := engine.dist_horizontal(ppos, step.scratch.wp)
  if d_wp > LA_WP_ARRIVE {
    if d_wp < step.scratch.best - PROGRESS_EPS {
      step.scratch.best = d_wp
      step.scratch.progress_at = ctx.now
      step.scratch.fails = 0
      return .Running
    }
    // Two ways to be blocked and one branch for both: the hop stopped closing (the plateau this has
    // always used), or the character is covering no ground at all, which is the same jam arriving a
    // good deal sooner. The motion clock gets a longer window here than a route leg gives it - the
    // answer to a stalled approach may be to DROP the mob, and that is worth more evidence than a
    // side-step is.
    if ctx.now - step.scratch.progress_at < STUCK_NS && !walk_jammed(&step.scratch, ctx.now, APPROACH_JAM_NS) {
      return .Running // still walking
    }
    if !sidestep {
      return .Failed // blocked - the fail edge decides what happens (normally skip_target)
    }
    // Committed to this target: step AROUND the obstacle instead of dropping it, flipping the side
    // every few stalls so a dead end eventually gets tried from the other direction.
    step.scratch.fails += 1
    if step.scratch.fails % HUNT_SIDESTEP_FLIP == 0 {
      s.hunt_side_flip = !s.hunt_side_flip
    }
    wp := hunt_sidestep_point(s, ppos, tpos, s.hunt_side_flip)
    if !write_dest_pos(s, ppos, wp) {
      return .Failed
    }
    remote_send_snapshot(s)
    walk_watch_arm(ctx, &step.scratch, ppos, wp)
    return .Running
  }

  // Reached the waypoint and still short of the target: aim the next leg. The mob has almost certainly
  // moved since the last one was chosen, so this re-reads it rather than continuing an old line.
  //
  // THE REACH PROBE IS DEBOUNCED, and it has to be. cand_reachable is a straight-LINE test, and a
  // multi-hop approach exists precisely because the straight line is not the path: rounding a prop, or
  // passing beside one, reads as blocked for a moment while a perfectly good route remains. Dropping
  // the target on a single reading killed every FAR pick about 700ms in - a hop covers 40-60% of what
  // is left, so this is the first thing that happens after one - and blacklisted a mob that was fine.
  // Only far picks hop at all, which is why it showed up as "the pack rung never lands and the
  // in-range rung always does", and why the ladder ground through a 25-mob cluster one give-up at a
  // time. The locked-target watch next door has forgiven exactly this since it was written; this now
  // uses its constant, so the two agree about how much clipping is normal.
  //
  // A genuinely blocked path is still caught, twice over: the second consecutive arrival fails here,
  // and the waypoint watchdog above measures a real stall rather than predicting one.
  if reach_gate_active(s) && !sidestep && !cand_reachable(s, world, ppos, tpos) {
    step.scratch.reach_blocked += 1
    if step.scratch.reach_blocked >= REACH_BLOCKED_DEBOUNCE {
      return .Failed // blocked on consecutive arrivals - this is not a clip, the way is shut
    }
  } else {
    step.scratch.reach_blocked = 0
  }
  if !script_approach_hop(ctx, step, ppos, tpos, opts) {
    return .Failed
  }
  return .Running
}


// Stay on the locked mob until it is gone, and be the one place that decides to give up on it.
//
// It folds in all three of auto's target-drop watches, because they share one input (is its HP
// falling?) and duplicating that across separate event blocks would give them racing baselines:
//   - combat watch   - stamp the moment its HP last fell; suppresses both drops below
//   - stuck plateau  - the distance stopped closing while still far = jammed on geometry

hold_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  focus, fok := read_focus_ptr(s)
  if !fok || focus == 0 {
    return .Done // nothing selected - nothing to hold
  }
  step.scratch.obj = focus
  step.scratch.best = 1e30
  step.scratch.progress_at = ctx.now
  step.scratch.probe_at = ctx.now + REACH_RECHECK_NS
  step.scratch.fails = 0
  step.scratch.hp_drop_at = 0
  if hp, hok := read_mob_hp(s, focus); hok {
    step.scratch.hp_last = hp
  }
  return .Running
}


hold_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, grace: f64) -> Step_Status {
  s := ctx.session
  sc := &step.scratch
  focus, fok := read_focus_ptr(s)
  if !fok {
    return .Running // transient read failure
  }
  if focus == 0 || focus != sc.obj || !focus_obj_live(s, focus) {
    return .Done // gone: killed, freed, or deselected. target_died says which.
  }

  // Combat watch. Only a strict DECREASE counts as damage - a rise is regen, a heal, or the allocator
  // handing this pointer to a different mob, and none of those are a fight.
  if hp, hok := read_mob_hp(s, focus); hok {
    if hp < sc.hp_last {
      sc.hp_drop_at = ctx.now
    }
    sc.hp_last = hp
  }
  in_combat := sc.hp_drop_at != 0 && ctx.now - sc.hp_drop_at < script_grace_ns(s, grace)

  // Pre-select: one background enumeration while the fight runs, anchored where the mob is (which is
  // where we will be standing when it dies), so the scan_mobs after the kill completes immediately.
  // This is all `preselect on|off` means now - there is no cache to invalidate, just a scan started
  // early or not.
  if setting_on(ctx, .Preselect) && !sc.flag && !s.scan_job.active && !s.scan_job.res_ready {
    if world, player, _, aok := tc_resolve_anchors(s); aok {
      if tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off)); tok {
        sc.flag = true
        tc_scan_request(s, s.script.cand_names[:], world, player, tpos, true, focus)
      }
    }
  }

  ppos, pok := read_player_pos(s)
  tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off))
  if !pok || !tok {
    return .Running
  }
  d := engine.dist_3d(ppos, tpos)

  // Stuck plateau. Arriving or landing hits keeps the window fresh, which is what stops a high-HP mob
  // fought from range - a legitimate plateau for the whole kill - from reading as a jam.
  switch {
  case d <= ARRIVE_DIST || in_combat:
    sc.best = d
    sc.progress_at = ctx.now
  case d < sc.best - PROGRESS_EPS:
    sc.best = d
    sc.progress_at = ctx.now
  case setting_on(ctx, .Stuck_Recovery) && ctx.now - sc.progress_at >= STUCK_NS:
    return .Failed // jammed on geometry while still far from it ('stuck off' holds on instead)
  }

  // Reach re-check: a mob can be dragged behind cover after it was locked. Probed on a slow cadence and
  // debounced, since clipping happens transiently while rounding a corner.
  if reach_gate_active(s) && ctx.now >= sc.probe_at {
    sc.probe_at = ctx.now + REACH_RECHECK_NS
    switch {
    case in_combat, d <= ARRIVE_DIST:
      sc.fails = 0 // demonstrably hitting it - a blocked sightline is moot
    case cand_reachable(s, script_world_ptr(s), ppos, tpos):
      sc.fails = 0
    case:
      sc.fails += 1
      if sc.fails >= REACH_BLOCKED_DEBOUNCE {
        return .Failed
      }
    }
  }
  return .Running
}

@(private = "file")
script_world_ptr :: proc(session: ^Session) -> uintptr {
  world, _, _, _ := tc_resolve_anchors(session)
  return world
}

// === THE VERBS ====================================================================================
//
// One block for the whole kill chain. The fine-grained blocks above it - scan_mobs, the eight pick_*
// rungs, lock_target, approach, hold_target, count_kill, skip_target - exist because a GRAPH had to
// draw the chain as wires, and drawing it was the only way to vary it. Measured across the corpus it
// was never varied: the same six-node chain is pasted about thirty times, and `dungeon_aoe` spends
// eight nodes saying "kill something", twice.
//
// So the chain becomes a state machine inside one block, driving exactly the same procs the blocks
// drove. Nothing about the FARMING changes - the ladder is still tc_pick_one, the walk is still
// approach_poll, the drop-watches are still hold_poll. What changes is that saying "kill things" is
// one row instead of fourteen nodes and six wires.
//
// A phase that gives up (nothing to pick, the walk jammed, the mob went unreachable) FAILS the block,
// and in a rule list that aborts the rule and re-reads from the top - which is what the fail wire to
// skip_target used to spell out. Blacklisting still happens, here, because that is not control flow.

// How often the attack key is re-pressed during a fight, press-to-press.
//
// IT USED TO BE A HARDCODED 1.2s - about one swing - on the reasoning that the client keeps swinging by
// itself and a re-press only has to recover an interrupted one. That reasoning covers the SWING and
// nothing else the key does. Pressing attack is also what makes the client PATH TO THE TARGET, which is
// how `kill` closes distance now that it does not walk itself, so a slow cadence is a slow walk-in as
// well as a slow fight - and it made the tool's own pressing worse than the in-game macro it exists to
// replace. It is `attack_rate_ms` in flyff.cfg now (`set attack_rate_ms <n>`), defaulting to ~10/sec.
//
// Floored at KEY_HOLD_NS: the press has to stay down long enough for the client to sample it once, so a
// cadence shorter than the dwell would mean releasing and re-pressing inside a single frame - which is
// the bug verb_press_tick was written to fix in the first place.
kill_repress_ns :: proc(ctx: ^Behaviour_Context) -> i64 {
  ms := int(setting_num(ctx, .Attack_Rate_Ms))
  if ms <= 0 {
    ms = FLYFF_ATTACK_RATE_MS
  }
  return max(i64(ms) * 1_000_000, KEY_HOLD_NS)
}

Kill_Phase :: enum {
  Scan, // one background enumeration
  Pick, // the whole ladder, in one call
  Lock, // revalidate and commit the selection
  Approach, // walk into range
  Fight, // hold it and press the key until it is gone
  Count, // tally the kill
}

@(rodata)
PARAMS_KILL := [?]Param_Spec {
  {
    name = "names", kind = .Names, optional = true, title = "Monster names",
    help = "Comma-separated list to hunt. Leave empty for any monster (or whatever 'auto' was started with).",
  },
  {
    name = "key", kind = .Key, optional = true, title = "Attack key",
    help = "The hotkey to attack with, such as F2. Pressed on a cadence for as long as the fight lasts. Leave empty if something else is doing the attacking (an always-on behaviour, or you).",
  },
  {
    name = "stop_within", kind = .Num, optional = true, def = 0, unit = "u", title = "Stop within", max_value = 200,
    help = "Walk until the monster is this close, in world units. 0 means walk all the way in - to within melee reach.",
  },
  {
    name = "sidestep", kind = .Num, optional = true, def = 0, unit = "bool", title = "Never give up",
    help = "On: never drop a blocked monster, side-step around the obstacle instead. This is what hunt mode was.",
  },
  {
    name = "in_range", kind = .Num, optional = true, def = 0, unit = "bool", title = "Only what is in reach",
    help = "On: never walk to a monster - take only what is already within attack range. This is what keeps a sweep on its lane.",
  },
  {
    name = "walk_in", kind = .Num, optional = true, def = 0, unit = "bool", title = "Walk there myself",
    help = "Off (the default): lock the monster and let the GAME walk you in - pressing the attack key makes the client path to its target, using the client's own pathfinding. On: drive the approach with waypoint hops instead, which is what you want when something else is doing the damage, or with 'Never give up' (side-stepping is walking).",
  },
}

// Press a key on a cadence, with a real DWELL between the down and the up.
//
// THE BUG THIS FIXES, because it is not obvious from the code that was here: both verbs used to do
// `key_post(down)` immediately followed by `key_post(up)`, and the client never saw it. Neuz samples
// its key table once a frame, so a key that goes down and comes back up inside the same instant is
// down on no frame at all - `kill` with an attack key would target, walk in, and never hit anything.
// KEY_HOLD_NS is the sampling margin press_key has always used; this is the same press, driven from a
// poll loop instead of from a step's start/exit pair.
//
// scratch.vk holds the key that is currently DOWN (0 = none) and scratch.deadline is when it went
// down, so one timestamp answers both "time to let go" and "time to press again". Going through
// key_hold rather than key_post registers the hold, so the run-level release-all still catches it on
// any path an exit cannot - a detach mid-press, most of all.
@(private = "file")
verb_press_tick :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, raw: string) {
  s := ctx.session
  if step.scratch.vk != 0 && ctx.now - step.scratch.deadline >= KEY_HOLD_NS {
    key_release(s, step.scratch.vk)
    step.scratch.vk = 0
  }
  // Still down, or not due yet. The cadence is measured press-to-press, so the dwell comes out of the
  // interval rather than being added to it.
  if step.scratch.vk != 0 || ctx.now - step.scratch.deadline < kill_repress_ns(ctx) {
    return
  }
  // A blank key means something else is doing the damage - an armed interrupt, or the player. That is
  // what `auto` has always done, so it has to stay expressible.
  key := script_arg(ctx, raw)
  if key == "" {
    return
  }
  vk, ok := vk_from_name(key)
  if !ok {
    return
  }
  step.scratch.deadline = ctx.now
  if key_hold(s, vk) {
    step.scratch.vk = vk
  }
}

// Let go of whatever verb_press_tick left down. Called from both verbs' exits, which is every path a
// step can leave by; keys_release_all behind that catches the rest.
@(private = "file")
verb_press_release :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if step.scratch.vk != 0 {
    key_release(ctx.session, step.scratch.vk)
    step.scratch.vk = 0
  }
}

@(private = "file")
kill_opts :: proc(step: ^Script_Step) -> Approach_Opts {
  return Approach_Opts {
    stop_within = f32(step.action.nums[0]),
    spread      = 0, // the scenic route is look-alive's business, not the verb's
    sidestep    = step.action.nums[1] != 0,
  }
}

// Should this `kill` drive the walk itself?
//
// DEFAULT NO, and that is how `auto` worked for its whole life before the rule-list cutover: it locked
// the mob and the CLIENT walked you in, because pressing the attack key makes Neuz path to its target.
// The client's own pathfinding beats waypoint hops - it knows the navmesh, we are raycasting straight
// lines - so the walk was never ours to do. The cutover folded the approach into the verb
// unconditionally, which is when `auto` started wandering between packs and dropping mobs mid-walk.
//
// SIDESTEP FORCES IT ON. "Never give up, step around the obstacle" IS walking; honouring the default
// there would leave `hunt` locking a mob it has no way of reaching. One place decides, so the two
// arguments cannot be set to a combination that means nothing.
@(private = "file")
kill_walks_itself :: proc(step: ^Script_Step) -> bool {
  return step.action.nums[3] != 0 || step.action.nums[1] != 0
}

act_kill_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  // The block's own names are the chart's answer; `auto 'Aibatt'` is a RUN-SCOPED override of it - the
  // same rule scan_mobs followed, kept so `auto <name>` still means what it always meant.
  spec := script_arg(ctx, step.action.strs[0])
  if spec == "" && len(s.auto_names) > 0 {
    spec = strings.join(s.auto_names[:], ",", context.temp_allocator)
  }
  script_set_cand_names(&s.script, spec)
  step.scratch.phase = int(Kill_Phase.Scan)
  if script_consume_batch(ctx) {
    // A batch prefetched during the last fight was waiting, so "no wait at all" can mean exactly that:
    // pick and lock in THIS tick rather than returning and letting the poll do it 20ms later. That
    // hand-back was the second half of the post-kill delay (see rules_walk) - between them a kill cost
    // two idle watcher ticks before the next target was selected, where the graph's walker chained
    // scan -> ladder -> lock without ever yielding.
    step.scratch.phase = int(Kill_Phase.Pick)
    return act_kill_poll(ctx, step)
  }
  // No prefetched batch, so this pick has to wait on a full enumeration - which is the expensive one.
  // Worth a trace row: it is the difference between an instant re-target and a visible pause, and
  // without it "picking felt slow" has no evidence behind it.
  script_trace(s, step.id, .Note, "kill: no prefetched batch - waiting on a fresh scan")
  if !script_request_scan(ctx) {
    return .Failed
  }
  return .Running
}

act_kill_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  opts := kill_opts(step)

  // Up to one pass per phase per tick. The cheap phases (pick, lock) chain within a single tick so a
  // kill starts the moment a scan lands, rather than losing 20ms to each hand-over; the phases that
  // wait on the world (scan, approach, fight) return out of the loop.
  for _ in 0 ..< len(Kill_Phase) {
    switch Kill_Phase(step.scratch.phase) {
    case .Scan:
      if script_consume_batch(ctx) {
        step.scratch.phase = int(Kill_Phase.Pick)
        continue
      }
      // The worker can be dropped mid-flight (a generation bump from `auto` stopping, a detach), so
      // re-request rather than waiting forever on a batch that will never arrive.
      if !s.scan_job.active && !script_request_scan(ctx) {
        return .Failed
      }
      return .Running

    case .Pick:
      // THE WHOLE LADDER IN ONE CALL. tc_pick_one is the composition the pick_* blocks were each one
      // rung of, so this is the same decision by the same code - it just stops being eight nodes and
      // seven fail wires.
      //
      // `in_range` swaps the whole ladder for the sweep rung, which is the one that may not propose a
      // walk. Rungs 1 and 7 (aggro, nearest) are distance-unbounded by design and would pull the
      // character off a painted lane - the single thing sweep mode exists to prevent.
      picked := step.action.nums[2] != 0 \
        ? script_run_rung(ctx, rung_sweep, Rung_Opts{engage = f64(opts.stop_within)}) \
        : script_run_rung(ctx, tc_pick_one)
      if picked != .Done {
        return .Failed // nothing eligible: the rule aborts and the list is re-read from the top
      }
      step.scratch.phase = int(Kill_Phase.Lock)
      continue

    case .Lock:
      // COMMIT-TIME REVALIDATION - the pick came off a batch that may be a second old and was measured
      // from wherever the last kill happened. Between the scan and here the mob can have wandered, been
      // dragged behind cover, or left the fence.
      tpos, tok := tc_precompute_still_valid(s, run.pick.obj, run.pick.pos)
      if !tok || !auto_commit_pick(s, run.pick.obj, tpos, run.pick.stage, run.pick.pack) {
        run.pick.set = false
        step.scratch.phase = int(Kill_Phase.Scan) // it went away under us - look again
        return .Running
      }
      run.pick.pos = tpos
      auto_avoid_clear(s) // one-shot steer hint, consumed by a pick that stuck
      // The mob is LOCKED at this point, whichever way we get to it - so with the walk left to the
      // client there is nothing between the pick and the fight, and the attack key starts landing on
      // the tick the target lights up. See kill_walks_itself.
      if !kill_walks_itself(step) {
        kill_begin_fight(ctx, step)
        return .Running
      }
      step.scratch.phase = int(Kill_Phase.Approach)
      switch approach_start(ctx, step, opts) {
      case .Done:
        kill_begin_fight(ctx, step)
        return .Running
      case .Failed:
        return kill_give_up(ctx, step, "could not start walking")
      case .Running:
      }
      return .Running

    case .Approach:
      switch approach_poll(ctx, step, opts) {
      case .Done:
        move_stop(s) // the approach block's exit, inlined - stop walking before the fight
        kill_begin_fight(ctx, step)
        return .Running
      case .Failed:
        move_stop(s)
        return kill_give_up(ctx, step, "walk jammed")
      case .Running:
        return .Running
      }

    case .Fight:
      // Re-press on a cadence. The client keeps swinging on its own, but a re-press is what recovers
      // from a swing that was interrupted, and it is what every chart in the corpus did by hand with a
      // press_key / wait 1.2 pair.
      verb_press_tick(ctx, step, step.action.strs[1])
      switch hold_poll(ctx, step, 0) {
      case .Done:
        step.scratch.phase = int(Kill_Phase.Count)
        continue
      case .Failed:
        return kill_give_up(ctx, step, "lost it")
      case .Running:
        return .Running
      }

    case .Count:
      // Only if it actually DIED. The hold ends on any disappearance - a kill, a despawn, a stray
      // deselect - and counting all three is how a kill counter starts lying.
      if kill_target_died(ctx) {
        kill_count(ctx)
      }
      run.pick.set = false
      return .Done
    }
  }
  return .Running
}

// Stopping mid-kill must not leave the character strolling at a waypoint or a key held down. This is
// the one path every ending goes through, which is what the approach block's own exit bought.
act_kill_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if Kill_Phase(step.scratch.phase) == .Approach {
    move_stop(ctx.session)
  }
  verb_press_release(ctx, step)
}

@(private = "file")
kill_begin_fight :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  step.scratch.phase = int(Kill_Phase.Fight)
  step.scratch.deadline = 0 // press on the very next poll
  hold_start(ctx, step)
}

// Blacklist it and fail. `steer=true` because we jammed trying to reach it, so the obstacle is roughly
// in its direction and the avoid rung should prefer the other side next pass.
//
// THE ABORT THIS CAUSES MUST NOT STAND ASIDE. Dropping a mob blacklists it for BLOCKED_NS, so the pick
// that follows is choosing from a strictly smaller pool and cannot come back with the same answer -
// which is exactly the condition that makes an immediate retry safe (see RULE_ABORT_BACKOFF_NS). The
// half-second was landing on every jam, lost target and refused walk-in, and on a one-rule list like
// `auto` there is nothing below to spend it on.
@(private = "file")
kill_give_up :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, reason: string) -> Step_Status {
  s := ctx.session
  run := &s.script
  // THE OBJECT, NOT run.pick.set. Several of the approach's exits clear `set` on their way out - the
  // mob died mid-walk, it drifted outside the fence, its position went unreadable - and this used to
  // read that as "there was nothing to give up on" and fall through to a bare clear_focus. So the
  // failures most likely to repeat were exactly the ones that blacklisted NOTHING, leaving the next
  // pick free to return the same mob and walk at it again. `obj` outlives `set`, and scratch.obj is
  // what the approach and the hold were actually working on, so between them there is always an answer.
  obj := run.pick.obj
  if obj == 0 {
    obj = step.scratch.obj
  }
  if obj == 0 {
    clear_focus(s)
    return .Failed
  }
  ppos, _ := read_player_pos(s)
  tpos, _ := engine.read_vec3(s.proc_info.handle, obj + uintptr(s.layout.pos_off))
  name, _ := read_mover_name(s, obj)
  // The console line auto_skip_blocked prints goes to whoever is watching the REPL; the trace row is
  // for whoever asks afterwards why the run has thirty aborts, which is the question that has no
  // answer without it.
  script_trace(s, step.id, .Note, "kill: gave up on '%s' - %s (blacklisted %.0fs)", name, reason, f64(BLOCKED_NS) / 1e9)
  auto_skip_blocked(s, obj, ppos, tpos, reason, true, ctx.now)
  run.pick = {}
  run.abort_made_progress = true // the pool shrank - retry immediately rather than standing aside
  return .Failed
}

@(private = "file")
kill_target_died :: proc(ctx: ^Behaviour_Context) -> bool {
  s := ctx.session
  run := &s.script
  if !run.pick.set {
    return false
  }
  if !focus_obj_live(s, run.pick.obj) {
    return true
  }
  hp, ok := read_mob_hp(s, run.pick.obj)
  return ok && hp <= 0
}

// The verb's kill site. Everything a kill MEANS lives in record_kill_event (the tally, the leaderboard
// attribution, the per-species count `kills_of` reads, the anchor the pocket/cluster rungs rank from,
// the radar laser + zap); what is left here is the console line, which is this caller's alone.
@(private = "file")
kill_count :: proc(ctx: ^Behaviour_Context) {
  s := ctx.session
  run := &s.script
  record_kill_event(s, run.pick.obj, run.pick.pos, ctx.now)
  // auto_stats measures from auto_start, which cli_auto sets. A chart started directly never went
  // through it, so without this the rate is computed against a zero epoch.
  if s.auto_start == 0 {
    s.auto_start = run.started_at
  }
  fmt.printf("\n[auto] %s\n", auto_stats(s, ctx.now))
  fmt.print("memscan> ")
}

// --- patrol ---------------------------------------------------------------------------------------
//
// Walk to the NEXT stop of a route, then finish. One stop per run of the block, so the rule list is
// re-read between stops and anything more urgent gets its turn - which is the whole reason a route is
// a verb here rather than a chain of 45 walk_to nodes. `wilds_v2` was 45 of them.
//
// THE CURSOR LIVES ON THE RUN, not in the program. That is the design's "state moves into the world":
// which stop you are walking to is a thing you can see on the radar, and an interrupting kill resumes
// the route at the same stop instead of restarting it at the top.

@(rodata)
PARAMS_PATROL := [?]Param_Spec {
  {
    name = "route", kind = .Str, optional = true, title = "Route",
    help = "Name of a saved waypoint set to walk. Leave empty to use the behaviour's own route.",
  },
  {
    name = "rejoin", kind = .Num, optional = true, def = 0, unit = "bool", title = "Rejoin where I am",
    help = "On: after a fight, carry on from the stop that is NEAREST rather than walking back to the one that " +
    "was owed. For a farm loop that walk back is the most obstacle-prone thing the route does - the fight " +
    "usually carried you past the stop, or around the prop the return line runs through - and the stops are " +
    "there to sweep ground, not to be visited in order. Only ever looks FORWARD, and only a few stops ahead, so " +
    "a route is never rewound and a long chase cannot skip most of a lap. Leave it off for a route whose order " +
    "means something - a dungeon path, anything with sections.",
  },
}

@(rodata)
PARAMS_ROUTE_GOTO := [?]Param_Spec {
  {
    name = "where", kind = .Str, title = "Stop or section",
    help = "The name of a stop on the route, or of a section - a section means its FIRST stop. Nothing walks: the cursor moves, and the next 'Patrol a route' sets off for it.",
  },
}

@(private = "file")
patrol_route_name :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> string {
  if named := strings.trim_space(script_arg(ctx, step.action.strs[0])); named != "" {
    return named
  }
  return ctx.session.script.route
}

PATROL_PHASE_WALK :: 0
PATROL_PHASE_DWELL :: 1

// A stalled leg's recovery ladder, and the budget above it.
//
// RUNG 1 IS A NUDGE AND A JUMP - re-issue the destination (the client does sometimes just need telling
// again) and jump, which clears the step, ledge or body that causes most of these and costs nothing
// when it does not. The rest are sidesteps, alternating side so a dead end is eventually tried from the
// other direction - or, when the collision oracle is trusted here, the side it says is open (see
// walk_step_side). They reuse hunt_sidestep_point, which `kill` has been proving for months.
//
// THE RUNG COUNT WENT UP AND THE LADDER GOT FASTER, which is not a contradiction. A jam is now called in
// about 0.7s instead of 2.5s (see the walk-stall watch), so a rung against an obstacle you are pressed
// into costs a third of what it used to - and the useful thing to do with that is try more directions,
// not give up sooner. What bounds the ladder is therefore wall time rather than the rung count: six
// rungs, or PATROL_STALL_BUDGET_NS of continuous unproductive recovery, whichever comes first. On the
// ambiguous stall (moving, not closing) the rungs still cost the full 2.5s each and the budget is what
// ends them, so the total time spent before a stop is declared unreachable is what it always was.
//
// The budget clock is reset by ground made TOWARD THE STOP, not by any movement - a recovery that
// worked buys its rungs back, one that only shuffled sideways does not.
PATROL_RECOVER_MAX :: 6
PATROL_STALL_BUDGET_NS :: i64(12_000_000_000)
PATROL_ATTEMPTS_MAX :: 3

// Ground made toward the stop that counts as "the recovery worked" and re-arms the ladder. One
// side-step's worth: less than that is the jitter of being shoved around an obstacle, more than that is
// a different part of the leg, and being stuck twice in different places is two stalls and not one.
PATROL_RECOVERED_DIST :: HUNT_SIDESTEP_DIST

// A gap between polls longer than this means the leg was not running. THE SAME FACT the motion clock
// keys off, and deliberately the same number: a route leg answers it with a re-aim and a re-baselined
// ladder, and the watch answers it by starting its observation again, but there is only one question
// being asked and two names for one threshold would eventually drift into two answers.
PATROL_RESUME_GAP_NS :: WALK_OBSERVE_GAP_NS

// The `rejoin` mode's two bounds (see waypoint_route_rejoin, which is where the reasoning lives). Five
// stops is a long chase and no more; the gain is one side-step's worth, the same figure the ladder uses
// for "that was real ground and not being shoved about".
PATROL_REJOIN_LOOKAHEAD :: 5
PATROL_REJOIN_GAIN :: HUNT_SIDESTEP_DIST

act_patrol_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  if !script_movement_ok(ctx, "patrol") {
    return .Failed
  }
  name := patrol_route_name(ctx, step)
  if name == "" {
    script_trace(s, step.id, .Error, "patrol: no route named, and the behaviour has none")
    return .Failed
  }
  // A `patrol <other route>` SWITCHES THE RUN onto that route, cursor and all. One route at a time is
  // the honest model: the cursor lives on the run, so two routes walked alternately would have shared
  // it and interleaved into nonsense. It also means everything downstream - the poll, `at stop`,
  // `in section`, the radar overlay - can just read run.route_set.
  if name != run.route {
    waypoint_set_free(&run.route_set)
    delete(run.route)
    run.route = strings.clone(name)
    if set, ok := waypoint_read(name); ok {
      run.route_set = set
    }
    run.route_stop, run.route_pass, run.route_attempts = 0, 0, 0
    run.route_done = false
  }
  if len(run.route_set.waypoints) == 0 {
    script_trace(s, step.id, .Error, "patrol: no route '%s' (or it has no stops)", name)
    return .Failed
  }
  // A `once` route that has been walked to the end. It ENDS THE RUN rather than merely failing, and the
  // difference matters: a bare failure would abort the rule, the list would re-read, `always` would
  // select patrol again, and the behaviour would spin failing at 50Hz forever with nothing to show for
  // it. A rule above this one still gets first refusal - `WHEN route finished DO <anything>` runs
  // before patrol is ever reached - so this is the default for a behaviour that did not say.
  if run.route_done {
    script_trace(s, step.id, .Note, "patrol: route '%s' is finished (it runs once) - stopping", name)
    run.stop_requested = true
    return .Failed
  }
  if run.route_stop < 0 || run.route_stop >= len(run.route_set.waypoints) {
    run.route_stop = 0
  }

  ppos, pok := read_player_pos(s)
  if !pok {
    return .Failed
  }
  // Asked BEFORE the stop is read, because it may well be a different stop - a leg starting after a
  // fight that ended somewhere down the loop is exactly the case this mode is for.
  patrol_rejoin(ctx, step, ppos)

  stop := run.route_set.waypoints[run.route_stop]
  // Y comes from the player: the walk is horizontal and the client owns the ground height. Same rule
  // walk_to follows, and the reason a route does not store Y at all.
  step.scratch.leg_dest = {stop.position[0], ppos[1], stop.position[1]}
  step.scratch.phase = PATROL_PHASE_WALK
  step.scratch.fails = 0
  step.scratch.polled_at = ctx.now
  step.scratch.dwell_ns = script_secs_ns(f64(stop.dwell))
  step.scratch.leg_best = engine.dist_horizontal(ppos, step.scratch.leg_dest)
  step.scratch.walk_stall_since = 0
  if !patrol_aim(ctx, step, ppos) {
    return .Failed
  }
  // A JUMP STOP jumps AND STILL WALKS. The destination write above has already turned the character to
  // face it, so the jump is directional, and the walk that follows finishes the approach - which is
  // exactly what the graph original did with a `jump_to` node pointed at the same coordinates as the
  // `walk_to` after it. Jumping without walking would clear the ledge and stop short of the stop.
  if stop.move == .Jump {
    act_jump_start(ctx, step) // a refused jump is the client's own guard talking; the walk continues
  }
  return .Running
}

// Move the cursor to the nearest stop ahead of it, when this patrol was told to rejoin rather than walk
// back. Returns true when the cursor moved, in which case the leg's destination and dwell have been
// re-derived from the new stop and the ladder starts clean - it is a different leg on a different line,
// and the rungs the old one spent were about an obstacle we may no longer be anywhere near.
@(private = "file")
patrol_rejoin :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, ppos: [3]f32) -> bool {
  run := &ctx.session.script
  if step.action.nums[0] == 0 || run.route_done || len(run.route_set.waypoints) == 0 {
    return false
  }
  stop, pass := waypoint_route_rejoin(
    run.route_set,
    run.route_stop,
    run.route_pass,
    {ppos[0], ppos[2]},
    PATROL_REJOIN_LOOKAHEAD,
    PATROL_REJOIN_GAIN,
  )
  if stop == run.route_stop {
    return false
  }
  script_trace(
    ctx.session,
    step.id,
    .Note,
    "patrol: rejoining at stop %d '%s' - nearer from here than the %d we were owed",
    stop + 1,
    waypoint_label(run.route_set, stop),
    run.route_stop + 1,
  )
  run.route_stop, run.route_pass = stop, pass
  run.route_attempts = 0
  point := run.route_set.waypoints[stop]
  step.scratch.leg_dest = {point.position[0], ppos[1], point.position[1]}
  step.scratch.dwell_ns = script_secs_ns(f64(point.dwell))
  step.scratch.fails = 0
  return true
}

// Aim the character at the leg's destination and re-arm the progress watchdog. THE ONE PLACE a patrol
// leg issues a destination, which is what stops the watchdog being left measuring against a point
// nothing is walking to - the bug shape that makes a stall detector either fire constantly or never.
@(private = "file")
patrol_aim :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, ppos: [3]f32) -> bool {
  if !write_dest_pos(ctx.session, ppos, step.scratch.leg_dest) {
    return false // refused (an avoid(!) fence zone) or the player could not be resolved
  }
  remote_send_snapshot(ctx.session)
  walk_watch_arm(ctx, &step.scratch, ppos, step.scratch.leg_dest)
  return true
}

// One leg of a route: walk to the stop, recover if the way is blocked, hold there if it asks, and hand
// control back. It is NOT act_walk_poll any more, and the difference is the whole point.
//
// WHAT act_walk_poll DID, AND WHY IT WAS WRONG HERE. Stalling for STUCK_NS made it post `Stuck`, print
// "moving on" and return DONE - i.e. report success. Nothing downstream could tell arriving from
// giving up, and because the cursor advanced at set-off the stop was silently abandoned: jammed at stop
// 12, the character set off for 13 having never been to 12, frequently on a line straight back through
// whatever had blocked it. That is the behaviour this replaces.
//
// The dwell at the end is the answer to "the scan needs longer here", and it is worth being clear about
// why it works: the block stays Running, and the rule list is re-arbitrated every tick regardless of
// what a block is doing, so a monster appearing one second into a four-second dwell hands control to
// the rule that cares on that tick.
act_patrol_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script

  // Holding at a stop already reached. The cursor moved on when we arrived, so there is nothing left
  // here but the clock - and the deadline is WALL TIME on purpose: if a monster interrupted the hold,
  // the monster is what the hold was there to find, and it should not then be served a second time.
  if step.scratch.phase == PATROL_PHASE_DWELL {
    return ctx.now >= step.scratch.deadline ? .Done : .Running
  }

  ppos, pok := read_player_pos(s)
  if !pok {
    return .Running // transient read failure - keep walking
  }
  // The destination's Y follows the player: the ground height under a stop is the client's business and
  // ours moves as we walk.
  step.scratch.leg_dest[1] = ppos[1]

  // RESUMED after something more urgent had control (rule 4: interruption resumes, it does not
  // restart). The fight moved the character and overwrote the destination, and the watchdog has been
  // counting the whole of it as no progress - so re-aim and re-arm rather than calling it a stall.
  // Without this a leg would burn a recovery rung on every kill and "fail" after four interruptions
  // with nothing ever having blocked it.
  gap := step.scratch.polled_at != 0 && ctx.now - step.scratch.polled_at > PATROL_RESUME_GAP_NS
  step.scratch.polled_at = ctx.now
  if gap {
    // THE RETURN TO THE ROUTE, which is where a route behaviour spends most of its time being stuck:
    // the fight is over, we are somewhere off the line, and the way back to the owed stop is the walk
    // that runs into things. `rejoin` answers that by not making the walk at all where the loop allows
    // it - and where it does not, the re-aim below is still the honest thing to do.
    patrol_rejoin(ctx, step, ppos)
    // The fight moved us, so the ladder's history is about a line we are no longer on. Re-baseline what
    // counts as progress from HERE rather than carrying a leg_best measured before the detour - without
    // this the first stall after a kill would find the leg apparently no closer than it ever was and
    // never buy its rungs back.
    step.scratch.leg_best = engine.dist_horizontal(ppos, step.scratch.leg_dest)
    step.scratch.walk_stall_since = 0
    patrol_aim(ctx, step, ppos)
    return .Running
  }

  d_leg := engine.dist_horizontal(ppos, step.scratch.leg_dest)
  if d_leg <= SWEEP_ARRIVE {
    return patrol_arrived(ctx, step)
  }
  // Ground made toward the STOP - not toward whatever side-step point is being walked - is the only
  // evidence a recovery worked, so it is what re-arms the ladder. A leg that jams by a rock, steps
  // around it and jams again thirty units later is two stalls with two full ladders, which is what a
  // person would say happened.
  if d_leg < step.scratch.leg_best - PATROL_RECOVERED_DIST {
    step.scratch.leg_best = d_leg
    step.scratch.fails = 0
    step.scratch.walk_stall_since = 0
  }
  // Reached a SIDESTEP waypoint without reaching the stop: aim at the stop again from the new angle.
  // That is what a sidestep buys - a different line, not a different destination.
  if engine.dist_horizontal(ppos, step.scratch.wp) <= SWEEP_ARRIVE {
    patrol_aim(ctx, step, ppos)
    return .Running
  }

  d := engine.dist_horizontal(ppos, step.scratch.wp)
  progress := walk_watch_poll(ctx, &step.scratch, ppos)
  switch progress {
  case .Moving:
    return .Running
  case .Disarmed:
    // Something took the mover off our destination - most often an attack pointing m_idDest at a mob.
    // Not an obstacle, so it costs no rung: state the destination again and carry on. If the client
    // still will not walk it, the motion clock is untouched and calls this JAMMED a moment later.
    walk_watch_reaim(ctx, &step.scratch, ppos)
    return .Running
  case .Jammed, .Adrift:
  // the ladder below
  }

  // STALLED. Post the signal on every stall, not only the ones we give up on: `WHEN walk got stuck DO
  // ...` is a rule somebody may have written, and it should see the first one.
  behaviour_raise(s, .Stuck, Behaviour_Signal{at = ctx.now, num = f64(d)})
  if step.scratch.walk_stall_since == 0 {
    step.scratch.walk_stall_since = ctx.now
  }
  step.scratch.fails += 1
  if step.scratch.fails > PATROL_RECOVER_MAX || ctx.now - step.scratch.walk_stall_since >= PATROL_STALL_BUDGET_NS {
    return patrol_leg_failed(ctx, step)
  }
  if step.scratch.fails == 1 {
    patrol_aim(ctx, step, ppos)
    act_jump_start(ctx, step)
    script_trace(s, step.id, .Note, "patrol: %s short of stop %d - nudge and jump", walk_stall_reason(progress), run.route_stop + 1)
    return .Running
  }
  left := walk_step_side(ctx, ppos, step.scratch.leg_dest)
  wp := hunt_sidestep_point(s, ppos, step.scratch.leg_dest, left)
  if !write_dest_pos(s, ppos, wp) {
    return patrol_leg_failed(ctx, step)
  }
  remote_send_snapshot(s)
  walk_watch_arm(ctx, &step.scratch, ppos, wp)
  script_trace(
    s,
    step.id,
    .Note,
    "patrol: %s - stepping %s around toward stop %d (try %d of %d)",
    walk_stall_reason(progress),
    left ? "left" : "right",
    run.route_stop + 1,
    step.scratch.fails,
    PATROL_RECOVER_MAX,
  )
  return .Running
}

// Arrived at the stop. THE CURSOR MOVES HERE, which is the whole difference from the old behaviour -
// a stop is owed until it is actually reached, so an interrupt mid-leg resumes it rather than skipping
// it, and a leg that gives up has not quietly consumed it either.
@(private = "file")
patrol_arrived :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  run := &ctx.session.script
  next, pass, done := waypoint_route_advance(run.route_set, run.route_stop, run.route_pass)
  run.route_stop, run.route_pass = next, pass
  run.route_attempts = 0
  if done {
    run.route_done = true
  }
  if step.scratch.dwell_ns <= 0 {
    return .Done
  }
  // This stop holds. Halt first: the destination write is still live, and a dwell that drifted the
  // last couple of units would be a dwell somewhere else.
  move_stop(ctx.session)
  step.scratch.phase = PATROL_PHASE_DWELL
  step.scratch.deadline = ctx.now + step.scratch.dwell_ns
  return .Running
}

// The recovery ladder is spent. Count it against the STOP and, when the budget is gone, END THE RUN.
//
// STOPPING RATHER THAN SKIPPING ON. The stops of a route are in an order for a reason, and a bot that
// quietly walks half a lap for an hour because one leg is blocked is worse than one that stops and says
// which stop it was - you can go and look at that stop. Everything above this is what makes it safe:
// ~10s of recovery per leg and PATROL_ATTEMPTS_MAX legs, so a transient jam (somebody standing in a
// doorway, a mob body) never reaches here.
@(private = "file")
patrol_leg_failed :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  run.route_attempts += 1
  label := waypoint_label(run.route_set, run.route_stop)
  if run.route_attempts < PATROL_ATTEMPTS_MAX {
    script_trace(
      s,
      step.id,
      .Warn,
      "patrol: could not reach stop %d '%s' (try %d of %d)",
      run.route_stop + 1,
      label,
      run.route_attempts,
      PATROL_ATTEMPTS_MAX,
    )
    return .Failed // the rule aborts; the list re-reads and this same stop is tried again
  }
  script_trace(s, step.id, .Error, "patrol: stop %d '%s' is unreachable - stopping", run.route_stop + 1, label)
  fmt.printf("\n[script] patrol: cannot reach stop %d '%s' after %d tries - the route is blocked, stopping.\n", run.route_stop + 1, label, run.route_attempts)
  fmt.print("memscan> ")
  run.stop_requested = true
  return .Failed
}

act_patrol_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  move_stop(ctx.session)
}

// --- route_goto ---------------------------------------------------------------------------------
//
// THE ROUTE'S ONE PIECE OF CONTROL FLOW THAT A RULE CAN DRIVE. `patrol` walks the cursor forward and
// `waypoint_route_advance` decides where forward is; nothing else could move it, which meant a route
// could be repeated a FIXED number of times (Route_Section.repeat) but never "until the thing I came
// here for is dead".
//
// THE SHAPE IT EXISTS FOR - the wilds totem pockets, which the node graph did with edges and the first
// rule-list conversion silently dropped. Three stops ring a totem's spawn, and the graph wired each
// failed scan back into the previous stop, so the ring was infinite: it could not leave without the
// kill. As a rule that is `WHEN at the last stop of the pocket AND that totem is not dead yet DO send
// the route back to the pocket`.
//
// IT DOES NOT WALK, and that is what keeps it composable. Moving the cursor is instant and the block is
// Done on the spot, so it cannot be interrupted half-applied and it does not fight `patrol` for the
// character - the next patrol leg simply sets off somewhere else.
//
// A rule that does this must be `once`. A `while` one would re-apply the rewind every tick, win the
// list every tick (it always succeeds, so there is no abort backoff to stand it aside), and starve the
// patrol it is trying to steer - the character would stand on the stop forever.
act_route_goto_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  want := strings.trim_space(script_arg(ctx, step.action.strs[0]))
  if want == "" {
    script_trace(s, step.id, .Error, "route_goto: no stop or section named")
    return .Failed
  }
  if len(run.route_set.waypoints) == 0 {
    script_trace(s, step.id, .Error, "route_goto '%s': the behaviour has no route to move", want)
    return .Failed
  }
  index, found := waypoint_find(run.route_set, want)
  if !found {
    script_trace(s, step.id, .Error, "route_goto: route '%s' has no stop or section called '%s'", run.route, want)
    return .Failed
  }
  run.route_stop = index
  run.route_pass = 0
  run.route_attempts = 0 // a re-walk is a fresh attempt at the leg, not a continuation of a failed one
  // A `once` route that had run off the end is walking again, so the latch has to come off with the
  // cursor - otherwise the next patrol reads route_done and stops the run instead.
  run.route_done = false
  script_trace(s, step.id, .Step, "route_goto: back to stop %d '%s'", index + 1, waypoint_label(run.route_set, index))
  return .Done
}

// --- aoe ------------------------------------------------------------------------------------------
//
// Press one key while anything is close enough to be caught by it. No target, no walk, no single mob
// to hold - which is what makes it a different verb from `kill` rather than a setting on it. Done when
// nothing is in range any more, so the rule list moves on to whatever is next.

@(rodata)
PARAMS_AOE := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Attack key",
    help = "The area-attack hotkey to press, such as F5.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 0, unit = "u", title = "Range", max_value = 200,
    help = "How far the attack reaches, in world units. 0 uses the configured attack range.",
  },
  {
    name = "target", kind = .Num, optional = true, def = 0, unit = "bool", title = "Keep one selected",
    help = "On: keep a monster selected while pressing, re-selecting when it dies. Some area skills refuse to fire with nothing targeted, and a self-centred one does not care - which is why this is off by default, and why every behaviour written before it is unchanged.",
  },
}

@(private = "file")
aoe_radius :: proc(session: ^Session, step: ^Script_Step) -> f32 {
  radius := f32(step.action.nums[0])
  if radius <= 0 {
    _, radius = pick_ranges(session)
  }
  return radius
}

@(private = "file")
aoe_in_range :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> bool {
  s := ctx.session
  radius := aoe_radius(s, step)
  ppos, pok := read_player_pos(s)
  if !pok {
    return false
  }
  for c in s.script.cands {
    if engine.dist_horizontal(ppos, c.pos) <= radius {
      return true
    }
  }
  return false
}

// KEEP SOMETHING SELECTED WHILE PRESSING, for an area skill that refuses to fire with an empty target.
//
// Only when the current one is gone, so the normal path costs one `focus_obj_live` read per poll. The
// preference is a monster ALREADY ATTACKING US: standing in a pile spamming, the thing that is going to
// stay in range and stay alive long enough to hold the cast is one that is coming to us, not a passive
// mob on the far edge of the circle that the next press may not even reach.
@(private = "file")
aoe_keep_target :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  s := ctx.session
  if s.script.pick.set && focus_obj_live(s, s.script.pick.obj) {
    return
  }
  radius := aoe_radius(s, step)
  ppos, pok := read_player_pos(s)
  if !pok {
    return
  }
  my_id, _ := read_player_objid(s) // 0 = cannot tell; every candidate then reads as not-aggro
  best, best_aggro := -1, false
  best_d := f32(1e30)
  for c, i in s.script.cands {
    d := engine.dist_horizontal(ppos, c.pos)
    if d > radius {
      continue
    }
    // c.aggro was measured when the batch was collected, which may be a second old and is the whole
    // question here - so re-read it rather than trusting the snapshot.
    aggro := my_id != 0 && mob_targets_player(s, c.obj, my_id)
    // An attacker beats a non-attacker outright; within the same class, nearest wins.
    if best >= 0 && (best_aggro && !aggro || best_aggro == aggro && d >= best_d) {
      continue
    }
    best, best_aggro, best_d = i, aggro, d
  }
  if best < 0 {
    return
  }
  c := s.script.cands[best]
  tpos, tok := tc_precompute_still_valid(s, c.obj, c.pos)
  if !tok || !auto_commit_pick(s, c.obj, tpos, .Nearest, 1) {
    return // it went away under us; the next poll looks again
  }
  s.script.pick = Script_Pick{set = true, obj = c.obj, pos = tpos, stage = .Nearest, pack = 1}
  name, _ := read_mover_name(s, c.obj)
  script_trace(s, step.id, .Note, "aoe: selected '%s' at %.1fu%s", name, best_d, best_aggro ? " (on me)" : "")
}

act_aoe_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  step.scratch.deadline = 0 // press on the very first poll
  step.scratch.started_at = ctx.now
  // ANY MONSTER, SAID OUT LOUD - and this fixes a live bug rather than only tidying up.
  //
  // run.cand_names is set by `kill` / `aoe_roam` / `pull` and is never reset between steps, so before
  // this line `aoe` SCANNED FOR WHATEVER THE PREVIOUS STEP WAS HUNTING. In `wilds` that is exactly the
  // shape: a kill rule names the four totems, and the `aoe q 30 until not aggro 30` cleanup that follows
  // it inherited those names - so its scan came back with the dead totem and nothing else, aoe_in_range
  // said false, and the step returned .Done on its first poll. The clear that was supposed to deal with
  // whatever came for the totem pressed nothing at all.
  //
  // Naming a monster is a rule ABOVE this one, the way it is everywhere else in the catalog.
  script_set_cand_names(&ctx.session.script, "")
  if !script_request_scan(ctx) {
    return .Failed
  }
  return .Running
}

act_aoe_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  script_consume_batch(ctx) // keep the candidate list fresh; a miss just reuses the last one
  if !s.scan_job.active && !s.scan_job.res_ready {
    script_request_scan(ctx)
  }
  if !aoe_in_range(ctx, step) {
    return .Done // nothing left in the circle
  }
  if step.action.nums[1] != 0 {
    aoe_keep_target(ctx, step)
  }
  verb_press_tick(ctx, step, step.action.strs[0])
  return .Running
}

act_aoe_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  verb_press_release(ctx, step)
  // Only drop the pick if WE took it. run.pick is shared with every other verb and the `picked`
  // condition reads it, so clearing it unconditionally would make an `aoe` step quietly erase a
  // selection it never made - a behaviour change for every file written before the target argument.
  if step.action.nums[1] != 0 {
    ctx.session.script.pick.set = false
  }
}

// --- aoe_roam: place ground zones so they do not overlap -------------------------------------------
//
// THE SHAPE THIS EXISTS FOR, because neither of the other two verbs is it. `aoe` stands still and
// presses while anything is in the circle; `kill` walks to ONE monster and fights until it dies.
// A ground-zone AoE is neither: the zone lasts several seconds and kills whatever wanders into it, so
// the character should never stand in it waiting - it should walk to the next group the last zone did
// NOT reach, drop another, and keep moving. Standing still is the failure mode, not the design.
//
// So the whole verb is one placement decision plus a walk. It finishes after every drop rather than
// looping internally, which is what lets a midboss appearing on top of you take the list on that tick
// (rule 1 of the model). The zone memory therefore cannot live in the step's scratch - it is on the
// session, cleared when a run begins.
//
// WHAT IT DOES NOT DO: notice whether anything actually died. The zone kills on its own over its
// lifetime and the character is elsewhere by then, so there is nothing to watch and no kill to count.
// That is a real difference from `kill` and is the reason this is a separate verb rather than a flag.

Aoe_Zone :: struct {
  pos: [3]f32, // where the character stood when the key went down
  t:   i64,
}

AOE_ZONE_MAX :: 32 // a ring; a zone older than its duration is dead anyway, so this only bounds memory

Aoe_Roam_Phase :: enum {
  Scan,
  Pick,
  Approach,
  Press,
}

// Remember a zone and drop the ones that have expired. Oldest-first eviction keeps the newest, which
// are the only ones that can still overlap anything.
@(private = "file")
aoe_zone_record :: proc(session: ^Session, pos: [3]f32, now: i64, life: i64) {
  live := make([dynamic]Aoe_Zone, 0, len(session.aoe_zones) + 1, context.temp_allocator)
  for z in session.aoe_zones {
    if now - z.t < life {
      append(&live, z)
    }
  }
  append(&live, Aoe_Zone{pos = pos, t = now})
  clear(&session.aoe_zones)
  start := max(0, len(live) - AOE_ZONE_MAX)
  for i in start ..< len(live) {
    append(&session.aoe_zones, live[i])
  }
}

// Is <pos> already inside a zone that is still burning?
@(private = "file")
aoe_zone_covers :: proc(session: ^Session, pos: [3]f32, radius: f32, now: i64, life: i64) -> bool {
  for z in session.aoe_zones {
    if now - z.t < life && engine.dist_horizontal(z.pos, pos) <= radius {
      return true
    }
  }
  return false
}

@(rodata)
PARAMS_AOE_ROAM := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Attack key",
    help = "The ground-zone hotkey to press once per stop, such as Q.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 3, unit = "u", title = "Zone radius", max_value = 100,
    help = "How far the zone reaches, in world units. A monster already inside a burning zone is not walked to - it is about to die anyway.",
  },
  {
    name = "duration", kind = .Duration, optional = true, def = 7, title = "Zone lasts", max_value = 120,
    help = "How long a zone keeps killing, in seconds. Only used to decide when the ground it covered is free to use again.",
  },
  {
    name = "cast", kind = .Duration, optional = true, def = 0.5, title = "Stand still after", max_value = 10,
    help = "How long to hold still after the press so the cast actually goes off. Walking away too early cancels it and nothing is cast at all - raise this if zones are not appearing.",
  },
  {
    name = "recover", kind = .Duration, optional = true, def = 0.3, title = "Then wait before moving", max_value = 10,
    help = "Extra wait after the cast before the next walk is issued. The attack animation eats a move command sent during it, which looks like standing still and attacking the same spot again - raise this if that happens.",
  },
}

// MONSTERS ATTACKING US ARE NEVER ROAM TARGETS. Not a setting, because a Script_Action carries exactly
// four numbers and the other four earn their slots - but also because there is no case for the other
// behaviour here: a ranged attacker stands off at a distance plinking away, and walking to it drags the
// roam off the ground it was working. Whatever is hitting you dies to a zone when it closes, and if it
// never closes it is not what this verb is for. A rule ABOVE the roam is how you say "deal with that
// first" - which is exactly what the boss rule already does.
AOE_ROAM_IGNORE_ATTACKERS :: true

// A candidate has to be this many zone-radii from every burning zone before it is worth walking to.
//
// THE GEOMETRY, because the obvious value is wrong. The zone is centred on the CHARACTER, not on the
// monster, and the walk stops once the monster is inside the prospective zone - so with an exclusion of
// one radius the next drop landed less than a radius from the last one and the two zones almost
// completely overlapped. Requiring 3R, and stopping the walk at 0.8R, puts the new centre at least
// 3R - 0.8R = 2.2R from the old one, which is the first value that guarantees they are DISJOINT (two
// circles of radius R need their centres 2R apart). That is the verb's entire claim, so it should fall
// out of the arithmetic rather than out of hoping.
AOE_ROAM_CLEARANCE :: f32(3)
AOE_ROAM_STOP_FRACTION :: f32(0.8)

// How much walking one extra monster in the zone is worth, in world units.
//
// Without this the pick is "the best cluster anywhere in the scan", which meant trekking across the map
// for a spot that caught one more - the opposite of what this verb is for, which is attack, move a
// little, attack. At 10 units per extra monster a pack of three twenty units away loses to a pair right
// next to you, and that is the right answer for a zone that recharges in seconds.
AOE_ROAM_WALK_PER_CATCH :: f64(10)

// How long to stand still after the press.
//
// THE FAILURE THIS EXISTS FOR: pressing the key and finishing immediately means the rule ends, the list
// re-reads, and the verb starts walking to the next spot on the very next tick - about 20ms later. The
// cast never completes, because moving cancels it. The character just runs around pressing a key that
// does nothing, which is exactly what it looked like.
//
// Half a second by default. The user measured the floor at about 0.1s, and the cost of overshooting is
// a few tenths of standing still against a zone that burns for seconds - so the default sits well clear
// of the edge rather than as close to it as possible.
// Cast plus recovery: the whole window during which a move command would be thrown away. They are two
// arguments because they are two different physical things to measure - the cast has to GO OFF, and
// then the attack animation has to END before the client accepts a new destination - and the symptom of
// getting either wrong is identical (the character stands there attacking the same spot), so being able
// to tune them apart is how you find which one it was.
@(private = "file")
aoe_roam_hold_ns :: proc(step: ^Script_Step) -> i64 {
  cast_secs := step.action.nums[2] > 0 ? step.action.nums[2] : 0.5
  recover_secs := step.action.nums[3] > 0 ? step.action.nums[3] : 0.3
  return script_secs_ns(cast_secs + recover_secs)
}

@(private = "file")
aoe_roam_life :: proc(step: ^Script_Step) -> i64 {
  return script_secs_ns(step.action.nums[1] > 0 ? step.action.nums[1] : 7)
}

@(private = "file")
aoe_roam_radius :: proc(step: ^Script_Step) -> f32 {
  return step.action.nums[0] > 0 ? f32(step.action.nums[0]) : 3
}

// Choose where to drop the next zone: the uncovered candidate that would catch the MOST monsters.
//
// The pack count is computed here against the ZONE's radius rather than read off run.cand_dens, and the
// difference is the whole point of the verb. cand_dens counts neighbours within density_radius(engage) -
// tens of units, the "is this a crowded part of the map" question the walking brain asks. A ground zone
// catches what is inside three units. A mob with four friends thirty units away is a bad cast and a good
// cand_dens score, so using that number here would pick exactly the wrong spots.
//
// Density is a preference, not a requirement ("ideally one with more monsters in its range, but not
// required"): with nothing clustered every score is 1 and this degrades to the nearest uncovered mob,
// which is what the old hand-wired chart did with pick_nearest.
@(private = "file")
aoe_roam_pick :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> bool {
  s := ctx.session
  run := &s.script
  if len(run.cands) == 0 {
    return false
  }
  pick_context, ok := script_pick_ctx(ctx, Rung_Opts{})
  if !ok {
    return false
  }
  radius := aoe_roam_radius(step)
  life := aoe_roam_life(step)
  clearance := radius * AOE_ROAM_CLEARANCE
  best, best_caught, covered, attackers := -1, 0, 0, 0
  best_score := f64(-1e30)
  for c, i in run.cands {
    if tc_cand_skip(s, pick_context, run.cands[:], i, nil) {
      continue
    }
    // See AOE_ROAM_IGNORE_ATTACKERS.
    if c.aggro && AOE_ROAM_IGNORE_ATTACKERS {
      attackers += 1
      continue
    }
    if aoe_zone_covers(s, c.pos, clearance, ctx.now, life) {
      covered += 1
      continue // too close to a zone that is still burning - casting here would just overlap it
    }
    // How many monsters a zone centred on this one would cover. Counts itself, so it is always >= 1.
    caught := 0
    for other in run.cands {
      if engine.dist_horizontal(c.pos, other.pos) <= radius {
        caught += 1
      }
    }
    // Catches, minus what the walk costs. See AOE_ROAM_WALK_PER_CATCH - a cluster is only worth going
    // to if it is not far enough away to have cast twice nearby in the meantime.
    score := f64(caught) - f64(c.d) / AOE_ROAM_WALK_PER_CATCH
    if score > best_score {
      best_score, best_caught, best = score, caught, i
    }
  }
  if best < 0 {
    if covered > 0 || attackers > 0 {
      script_trace(
        s, step.id, .Note,
        "aoe_roam: nothing to cast at (%d too near a burning zone, %d attacking us)",
        covered, attackers,
      )
    }
    return false
  }
  c := run.cands[best]
  run.pick = Script_Pick {
    set   = true,
    obj   = c.obj,
    pos   = c.pos,
    // Only call it a density pick when the zone will actually catch a GROUP - a lone monster is a
    // nearest pick however it was scored, and the stage tally has to stay honest to be worth printing.
    stage = best_caught > 1 ? .Density : .Nearest,
    pack  = best_caught,
  }
  s.pick_stage_counts[run.pick.stage] += 1
  return true
}

act_aoe_roam_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  // Any monster. The named things (a midboss, a boss) are handled by a rule ABOVE this one, which is
  // what "drop everything for it" means in a list - so the roam itself never needs a name filter.
  script_set_cand_names(&s.script, "")
  step.scratch.phase = int(Aoe_Roam_Phase.Scan)
  if script_consume_batch(ctx) {
    step.scratch.phase = int(Aoe_Roam_Phase.Pick)
    return .Running
  }
  if !script_request_scan(ctx) {
    return .Failed
  }
  return .Running
}

act_aoe_roam_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  // STOP AS SOON AS THE TARGET IS INSIDE THE PROSPECTIVE ZONE, rather than closing to melee reach the
  // way `kill` does. The zone is centred on the character and catches everything within its radius, so
  // the last couple of units of walking buy nothing - and they were most of the "why is it walking so
  // much between casts". The 0.8 is margin for a monster that is still moving; see AOE_ROAM_CLEARANCE
  // for how it combines with the spacing rule to keep consecutive zones apart.
  // Sidestep on, because giving up on a blocked trash mob just to pick the one behind it is how a roam
  // turns into a stall.
  opts := Approach_Opts {
    stop_within = aoe_roam_radius(step) * AOE_ROAM_STOP_FRACTION,
    sidestep    = true,
  }

  for _ in 0 ..< len(Aoe_Roam_Phase) {
    switch Aoe_Roam_Phase(step.scratch.phase) {
    case .Scan:
      if script_consume_batch(ctx) {
        step.scratch.phase = int(Aoe_Roam_Phase.Pick)
        continue
      }
      if !s.scan_job.active && !script_request_scan(ctx) {
        return .Failed
      }
      return .Running

    case .Pick:
      if !aoe_roam_pick(ctx, step) {
        return .Failed // nothing worth walking to; the rule aborts and the list is re-read
      }
      step.scratch.phase = int(Aoe_Roam_Phase.Approach)
      switch approach_start(ctx, step, opts) {
      case .Done:
        move_stop(s) // already in range - halt anyway, or the cast below is cancelled by a live walk
        step.scratch.phase = int(Aoe_Roam_Phase.Press)
        step.scratch.deadline = 0 // press on the very next poll
        continue
      case .Failed:
        run.pick.set = false
        return .Failed
      case .Running:
      }
      return .Running

    case .Approach:
      switch approach_poll(ctx, step, opts) {
      case .Done:
        move_stop(s) // stand still for the cast, or the zone lands behind us
        step.scratch.phase = int(Aoe_Roam_Phase.Press)
        step.scratch.deadline = 0
        continue
      case .Failed:
        move_stop(s)
        return .Failed
      case .Running:
        return .Running
      }

    case .Press:
      // ONE press, HELD ACROSS TICKS.
      //
      // THE TRAP HERE, which this verb fell into first time out: returning .Done the instant the key
      // goes down makes the walker run this step's EXIT in the same tick, and the exit releases the key.
      // Neuz samples its key table once a frame, so a key that goes down and up inside one instant is
      // down on no frame at all - the cast simply never happens. It is the same bug that once made
      // `kill` target things and walk in and never hit them. So: press, then stay Running until the
      // client has had KEY_HOLD_NS to see it, and only then finish.
      if !step.scratch.flag {
        key := script_arg(ctx, step.action.strs[0])
        if key == "" {
          script_trace(s, step.id, .Error, "aoe_roam: no attack key configured")
          return .Failed
        }
        vk, vok := vk_from_name(key)
        if !vok {
          script_trace(s, step.id, .Error, "aoe_roam: '%s' is not a key name", key)
          return .Failed
        }
        ppos, pok := read_player_pos(s)
        if !pok {
          return .Running
        }
        if !key_hold(s, vk) {
          return .Running // the key could not be posted; try again next tick
        }
        step.scratch.vk = vk
        step.scratch.deadline = ctx.now
        step.scratch.flag = true
        last := len(s.aoe_zones) > 0 ? engine.dist_horizontal(s.aoe_zones[len(s.aoe_zones) - 1].pos, ppos) : -1
        aoe_zone_record(s, ppos, ctx.now, aoe_roam_life(step))
        // The gap from the previous drop IS the verb's claim. Tracing it is how "do these overlap" gets
        // answered by reading, rather than by watching and guessing.
        if last < 0 {
          script_trace(s, step.id, .Note, "aoe_roam: zone 1, %s (catches %d)", key, run.pick.pack)
        } else {
          script_trace(s, step.id, .Note, "aoe_roam: zone %d, %.1fu from the last (catches %d)", len(s.aoe_zones), last, run.pick.pack)
        }
        return .Running
      }
      // Let go once the client has had time to sample the key down...
      if step.scratch.vk != 0 && ctx.now - step.scratch.deadline >= KEY_HOLD_NS {
        verb_press_release(ctx, step)
      }
      // ...but DO NOT FINISH YET. Finishing hands the list back, and the next thing it does is start
      // walking to the following spot - which cancels the cast before it goes off. Standing still here
      // is the whole difference between a zone appearing and a character jogging around pressing a key
      // that does nothing. And the wait has to outlast the attack ANIMATION as well as the cast, because
      // a destination written while the animation is playing is thrown away - which looks the same from
      // outside as never having moved, and then the next cycle casts at the same spot again. See
      // aoe_roam_hold_ns.
      if ctx.now - step.scratch.deadline < aoe_roam_hold_ns(step) {
        return .Running
      }
      verb_press_release(ctx, step) // no-op unless cast is shorter than the hold
      run.pick.set = false
      return .Done
    }
  }
  return .Running
}

act_aoe_roam_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if Aoe_Roam_Phase(step.scratch.phase) == .Approach {
    move_stop(ctx.session)
  }
  verb_press_release(ctx, step)
}

// --- pull: drag a group onto us with one targeted splash -------------------------------------------
//
// THE COLLECT HALF OF AN AOE FARM, and the reason none of the other three verbs is it. `kill` commits
// to one monster and fights it. `aoe` stands still and presses. `aoe_roam` drops a zone on the GROUND
// centred on the character and never selects anything. This one SELECTS a monster and casts a splash
// AT it, because the skill it exists for is target-centred - so the interesting question is which
// monster has the most friends inside the splash radius, and the answer has to be measured around the
// TARGET rather than around us.
//
// It finishes after every cast, like `aoe_roam` and for the same reason: a rule above it gets its turn
// between pulls. And it fails when there is nothing left worth pulling, which is what a rule list reads
// as "the collecting is done" - see the seeded `aoefarm` behaviour.
//
// WHAT IT DOES NOT DO: kill anything. A pull is one cast to make a group angry; the killing is the
// clear phase, which is `aoe` standing still. Trying to do both in one verb is how you get a character
// that walks away from a pile it just built.

Pull_Phase :: enum {
  Scan,
  Pick,
  Approach,
  Lock,
  Press,
}

@(rodata)
PARAMS_PULL := [?]Param_Spec {
  {
    name = "key", kind = .Key, title = "Splash key",
    help = "The targeted area skill to pull a GROUP with, such as F1. Cast at the monster with the most idle neighbours around it.",
  },
  {
    name = "single_key", kind = .Key, optional = true, title = "Single-target key",
    help = "A faster skill for a monster standing entirely alone, where the splash would buy nothing. Leave empty to always use the splash key.",
  },
  {
    name = "radius", kind = .Num, optional = true, def = 6, unit = "u", title = "Splash radius", max_value = 100,
    help = "How far the splash reaches AROUND THE TARGET, in world units. This is what decides which monster is worth casting at - and what counts as 'alone' for the single-target key.",
  },
  {
    name = "cast_range", kind = .Num, optional = true, def = 0, unit = "u", title = "Cast from", max_value = 200,
    help = "How close to get before casting, in world units. 0 uses the configured attack range. This is deliberately NOT melee reach: walking into the middle of a group you are about to anger is the opposite of what a pull wants.",
  },
  {
    name = "cast", kind = .Duration, optional = true, def = 0.5, title = "Stand still after", max_value = 10,
    help = "How long to hold still after the press so the cast actually goes off. Walking away too early cancels it and nothing is cast at all - raise this if monsters are not turning to chase you.",
  },
  {
    name = "recover", kind = .Duration, optional = true, def = 0.3, title = "Then wait before moving", max_value = 10,
    help = "Extra wait after the cast before the next walk is issued. The attack animation eats a move command sent during it, which looks like standing still and casting at the same spot again - raise this if that happens.",
  },
}

// How long a pulled clump stays off the candidate list, in nanoseconds.
//
// THE LAG THIS EXISTS FOR: a pull makes monsters angry via the SERVER, and we only learn about it when
// the server mirrors the new m_idDest back into each mover. Until that lands they still read as idle,
// so the very next tick would score the same clump highest and cast at it again. Aggro is the real
// memory - this only covers the second or two before it becomes visible.
PULL_MEMORY_NS :: i64(3_000_000_000)

// How much walking one extra monster in the splash is worth, in world units.
//
// Same value and the same argument as AOE_ROAM_WALK_PER_CATCH: a pack of three twenty units away loses
// to a pair right next to you. It matters more here, because the monsters already pulled are chasing
// the character and will DE-AGGRO if it drags them too far from where they were collected. Keeping each
// pull short is what keeps the pile together, so this is a leash as much as it is a preference.
PULL_WALK_PER_CATCH :: f64(10)

// Units of room the pile must still have after walking to a pull. Not a knob: it exists to absorb the
// couple of units a remote monster's position is interpolated by plus the fact that it trails you into
// the cast rather than standing on you, and a number the user has to tune is a number that will be
// wrong on someone's map. Ten units against a 120-unit circle is under a tenth of the budget.
PULL_HOLD_MARGIN :: f32(10)

@(private = "file")
pull_radius :: proc(step: ^Script_Step) -> f32 {
  return step.action.nums[0] > 0 ? f32(step.action.nums[0]) : 6
}

@(private = "file")
pull_cast_range :: proc(session: ^Session, step: ^Script_Step) -> f32 {
  if step.action.nums[1] > 0 {
    return f32(step.action.nums[1])
  }
  _, engage := pick_ranges(session)
  return engage
}

// Cast plus recovery: the whole window during which a move command would be thrown away. Two arguments
// rather than one for the reason written out at aoe_roam_hold_ns - they are two things to measure and
// the symptom of getting either wrong is identical.
@(private = "file")
pull_hold_ns :: proc(step: ^Script_Step) -> i64 {
  cast_secs := step.action.nums[2] > 0 ? step.action.nums[2] : 0.5
  recover_secs := step.action.nums[3] > 0 ? step.action.nums[3] : 0.3
  return script_secs_ns(cast_secs + recover_secs)
}

// Choose what to cast at: the eligible, NOT-yet-angry monster whose splash would catch the most other
// not-yet-angry monsters, discounted by how far we would have to walk.
//
// PURE, and separated from the session for exactly that reason - this is the only new arithmetic in the
// verb and it is the half that cannot be checked by watching. <skipped> is the caller's tc_cand_skip
// verdict per candidate, so fence, blacklist, reach and cooldown stay in one place. See
// pull_best_selftest.
//
// THREE THINGS THE SCORE DELIBERATELY DOES:
//
//   - IT COUNTS ONLY IDLE NEIGHBOURS. A monster already chasing us does not need pulling, so a clump of
//     five that are all on us already scores 1, not 5, and loses to a genuine pair. Counting everything
//     would send the character back to a group it had finished collecting.
//   - IT NEVER RETURNS AN ANGRY MONSTER. Same reason, stated as the definition rather than as a
//     preference: pulling what is already coming for you is a wasted cast.
//   - IT MEASURES AROUND THE CANDIDATE, not around the player. cand_dens counts within
//     density_radius(engage), tens of units - the "is this a crowded part of the map" question. A splash
//     catches what is within six. Scoring on the former would pick exactly the wrong monsters.
pull_best :: proc(
  cands: []TC_Cand,
  skipped: []bool,
  zones: []Aoe_Zone,
  radius: f32,
  now: i64,
  hold: []Hold_Constraint = nil,
) -> (
  idx: int,
  catches: int,
  covered: int,
  attackers: int,
  unreachable: int,
) {
  idx, catches = -1, 0
  best_score := f64(-1e30)
  for c, i in cands {
    if i < len(skipped) && skipped[i] {
      continue
    }
    if c.aggro {
      attackers += 1
      continue
    }
    // WOULD GOING THERE COST US THE PILE WE ALREADY HAVE? Casting means walking to this monster, and
    // every monster already chasing us walks there too - so the cast spot has to be inside the region
    // they can all still be held in (leash.odin). This is the one gate that makes "collect until there
    // is nothing left" terminate on the geometry instead of on running out of map: when everything
    // remaining is out of reach, the verb fails, and a rule list reads that as "the collecting is done".
    //
    // FAILS OPEN by construction. <hold> is empty until the tracker has measured anchors, and
    // hold_worst over an empty set is -inf, so an unconfigured or cold session pulls exactly as it did
    // before. A guess never stops the character from farming.
    if len(hold) > 0 {
      if excess, _ := hold_worst(hold, c.pos); excess > -PULL_HOLD_MARGIN {
        unreachable += 1
        continue
      }
    }
    // Cast at this clump recently? The server has not told us it is angry yet - see PULL_MEMORY_NS.
    //
    // ONE RADIUS, NOT THE ROAM'S THREE, and the difference is the whole geometry. aoe_roam's zone is
    // centred on the CHARACTER after a walk that closes on the monster, so its recorded point is not
    // where the next zone would land and it needs 3R of clearance to keep circles disjoint. A pull is
    // centred on the TARGET, whose position is exactly what was recorded, so one radius already means
    // "inside the splash that just went off".
    hit := false
    for z in zones {
      if now - z.t < PULL_MEMORY_NS && engine.dist_horizontal(z.pos, c.pos) <= radius {
        hit = true
        break
      }
    }
    if hit {
      covered += 1
      continue
    }
    // How many idle monsters a splash centred on this one would catch. Counts itself, so it is >= 1.
    caught := 0
    for other in cands {
      if !other.aggro && engine.dist_horizontal(c.pos, other.pos) <= radius {
        caught += 1
      }
    }
    score := f64(caught) - f64(c.d) / PULL_WALK_PER_CATCH
    if score > best_score {
      best_score, catches, idx = score, caught, i
    }
  }
  if idx < 0 {
    catches = 0
  }
  return
}

// The four claims pull_best makes, each against a hand-built field with the player at the origin.
//
// This is the only part of the verb that is arithmetic rather than sequencing, and it is the part that
// cannot be checked by watching: "it pulled the wrong group" and "it pulled the right group and the
// server was slow" look identical from a chair. Every case is built so exactly one answer is correct.
pull_best_selftest :: proc() {
  fmt.println("  --- pull: which group to drag over ---")
  fails := 0
  RADIUS :: f32(6)
  // A FIXED clock, not time.now(). Nothing here measures elapsed time - the zone cases only need two
  // stamps a known distance apart - and a suite that reads the wall clock is a suite that can go flaky
  // on a slow machine. Same discipline as the rule-list fixtures.
  now :: i64(1_000_000_000_000)

  check :: proc(fails: ^int, label: string, got, want: int) {
    if got != want {
      fmt.eprintfln("  FAIL: %s - got %d, want %d", label, got, want)
      fails^ += 1
    }
  }

  // A lone monster on one side, and a trio on the other that all sit inside one splash of each other.
  // Lone scores 1 - 8/10 = 0.2; the nearest trio member scores 3 - 10/10 = 2.0, the others 1.98 and 1.8.
  // So the trio wins and its NEAREST member is the answer, uniquely.
  //
  // The 18 units between the lone one and the trio is load-bearing, and getting it wrong is what this
  // fixture caught first time out: at 5 units apart the "lone" monster was inside the trio's splash, so
  // the count was 4 rather than 3 and one zone covered the entire field. A fixture for a radius test has
  // to put its groups more than one radius apart or it is not testing groups at all.
  field := [?]TC_Cand {
    {obj = 0x100, pos = {-8, 0, 0}, d = 8},
    {obj = 0x101, pos = {10, 0, 0}, d = 10},
    {obj = 0x102, pos = {12, 0, 0}, d = 12},
    {obj = 0x103, pos = {10, 0, 2}, d = 10.198},
  }
  LONE :: 0
  TRIO_NEAR :: 1

  cands := field
  idx, catches, _, _, _ := pull_best(cands[:], nil, nil, RADIUS, now)
  check(&fails, "the densest group is not the one picked", idx, TRIO_NEAR)
  check(&fails, "the splash catch count is wrong", catches, 3)

  // AN ANGRY MONSTER IS NEVER A PULL TARGET - it is already coming, so a cast at it is wasted. With
  // nothing else on the field the honest answer is "nothing to pull", not "the least bad of these".
  //
  // A FIELD OF NOTHING BUT ATTACKERS, deliberately, because the softer version of this case proves
  // nothing: with a lone idle monster to fall back on the ladder picks it whether or not attackers are
  // excluded, so the assertion passes with the rule deleted. This one cannot.
  all_angry := [?]TC_Cand {
    {obj = 0x110, pos = {2, 0, 0}, d = 2, aggro = true},
    {obj = 0x111, pos = {3, 0, 0}, d = 3, aggro = true},
    {obj = 0x112, pos = {2, 0, 1}, d = 2.236, aggro = true},
  }
  idxA, catchesA, _, attackersA, _ := pull_best(all_angry[:], nil, nil, RADIUS, now)
  check(&fails, "an angry monster was picked as a pull target", idxA, -1)
  check(&fails, "a refused field still reported a catch count", catchesA, 0)
  check(&fails, "the attacker tally is wrong", attackersA, 3)

  // ...AND THEY DO NOT COUNT AS CATCHES. A straggler standing in the middle of the pile you already
  // pulled looks like a wonderful splash target and is worth exactly one monster - everything around it
  // is a job already done. Getting this wrong sends the character back to the pile it just left.
  //
  // The lone one further out (1 catch, closer) has to beat the straggler (also 1 catch, further), and
  // would lose badly to it if the three attackers were counted.
  pile := [?]TC_Cand {
    {obj = 0x120, pos = {-8, 0, 0}, d = 8},
    {obj = 0x121, pos = {10, 0, 0}, d = 10}, // the straggler, ringed by monsters already on us
    {obj = 0x122, pos = {11, 0, 0}, d = 11, aggro = true},
    {obj = 0x123, pos = {10, 0, 1}, d = 10.05, aggro = true},
    {obj = 0x124, pos = {12, 0, 0}, d = 12, aggro = true},
  }
  idx2, catches2, _, attackers, _ := pull_best(pile[:], nil, nil, RADIUS, now)
  check(&fails, "a straggler in an already-pulled pile outscored a free monster", idx2, 0)
  check(&fails, "angry neighbours were counted as catchable", catches2, 1)
  check(&fails, "the attacker tally is wrong with a mixed field", attackers, 3)

  // A CLUMP WE JUST CAST AT IS OFF THE LIST until the server tells us it is angry - see PULL_MEMORY_NS.
  // The zone is recorded at the TARGET, so one radius already means "inside the splash that went off".
  cands = field
  zones := [?]Aoe_Zone{{pos = {10, 0, 0}, t = now}}
  idx3, _, covered, _, _ := pull_best(cands[:], nil, zones[:], RADIUS, now)
  check(&fails, "a clump that was just pulled got pulled again", idx3, LONE)
  check(&fails, "the just-pulled tally is wrong", covered, 3)

  // ...and only until it expires, or the character would refuse to re-pull ground it worked minutes ago.
  stale := [?]Aoe_Zone{{pos = {10, 0, 0}, t = now - 2 * PULL_MEMORY_NS}}
  idx4, _, covered4, _, _ := pull_best(cands[:], nil, stale[:], RADIUS, now)
  check(&fails, "an expired pull was still blocking the ground", idx4, TRIO_NEAR)
  check(&fails, "an expired pull was counted as covering", covered4, 0)

  // THE CALLER'S SKIP VERDICT IS HONOURED - this is fence, blacklist, reach and cooldown arriving as one
  // flag, so if it were ignored the verb would walk at monsters the picker had already refused.
  cands = field
  skipped := [?]bool{false, true, true, true}
  idx5, _, _, _, _ := pull_best(cands[:], skipped[:], nil, RADIUS, now)
  check(&fails, "a candidate the picker refused was pulled anyway", idx5, LONE)

  // WALKING COSTS. A pair at your feet beats a trio across the field: every step away drags the pile
  // already chasing you, and monsters de-aggro once pulled too far from where they were collected.
  far := [?]TC_Cand {
    {obj = 0x200, pos = {2, 0, 0}, d = 2},
    {obj = 0x201, pos = {2, 0, 2}, d = 2.828},
    {obj = 0x202, pos = {40, 0, 0}, d = 40},
    {obj = 0x203, pos = {42, 0, 0}, d = 42},
    {obj = 0x204, pos = {40, 0, 2}, d = 40.05},
  }
  idx6, catches6, _, _, _ := pull_best(far[:], nil, nil, RADIUS, now)
  check(&fails, "it trekked across the field for one extra monster", idx6, 0)
  check(&fails, "the near pair's catch count is wrong", catches6, 2)

  // THE PILE COMES FIRST. Once monsters are chasing us, walking to the next clump drags them with us -
  // so a clump outside the region they can all still be held in is not a pull, it is a trade. The gate
  // has to bite when it should, stay silent when the tracker knows nothing, and be the thing that ENDS
  // the collecting (idx < 0) rather than quietly picking something closer.
  {
    // One monster already on us, tagged at the origin: the pile can be held anywhere within 120 of it.
    hold := []Hold_Constraint{{obj = 99, center = {0, 0, 0}, radius = LEASH_RETURN_TO_BEGIN, kind = .Engage, exact = true}}
    near_and_far := []TC_Cand {
      {obj = 1, d = 200, pos = {0, 0, 200}}, // outside: fetching it would drag the pile 200 out
      {obj = 2, d = 40, pos = {0, 0, 40}},   // inside, and worth less on distance alone
    }
    idx7, _, _, _, unreachable7 := pull_best(near_and_far[:], nil, nil, RADIUS, now, hold)
    check(&fails, "a clump outside the hold region was pulled anyway", idx7, 1)
    check(&fails, "the out-of-region clump was not counted as such", unreachable7, 1)
    // Everything out of region => nothing to pull, which is how the rule list learns to stop collecting.
    only_far := []TC_Cand{{obj = 1, d = 200, pos = {0, 0, 200}}}
    idx8, _, _, _, _ := pull_best(only_far[:], nil, nil, RADIUS, now, hold)
    check(&fails, "collecting did not end when every clump left would cost the pile", idx8, -1)
    // ...and with no measured anchors the gate is silent, so a cold session pulls as it always did.
    idx9, _, _, _, unreachable9 := pull_best(only_far[:], nil, nil, RADIUS, now, nil)
    check(&fails, "an empty hold set refused a pull; the gate must fail open", idx9, 0)
    check(&fails, "an empty hold set counted a refusal", unreachable9, 0)
  }

  if fails == 0 {
    fmt.println("  PASS: the densest idle group wins, angry monsters are neither picked nor counted, a just-pulled clump is skipped until it expires, the picker's refusals are honoured, a near pair beats a far trio, and a clump that would cost the pile is refused - with no anchors, never")
  }
}

@(private = "file")
pull_pick :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> bool {
  s := ctx.session
  run := &s.script
  if len(run.cands) == 0 {
    return false
  }
  pick_context, ok := script_pick_ctx(ctx, Rung_Opts{})
  if !ok {
    return false
  }
  skipped := make([]bool, len(run.cands), context.temp_allocator)
  for i in 0 ..< len(run.cands) {
    skipped[i] = tc_cand_skip(s, pick_context, run.cands[:], i, nil)
  }
  // The region the pile can still be held in, from MEASURED anchors only (see hold_constraints_engaged).
  hold := hold_constraints_engaged(s.leash, run.cands[:])
  idx, catches, covered, attackers, unreachable := pull_best(run.cands[:], skipped, s.aoe_zones[:], pull_radius(step), ctx.now, hold)
  if idx < 0 {
    // WHY there was nothing, in one sentence. The picker's own reasons plus the three this verb adds -
    // without them "it stopped collecting" has no evidence behind it, and the user runs this, not me.
    census := tc_skip_census(s, pick_context, run.cands[:], nil)
    why := tc_skip_census_text(census)
    script_trace(
      s, step.id, .Note,
      "pull: %d candidates, none worth pulling (%d already on me, %d just pulled, %d too far to reach without losing the pile%s%s)",
      len(run.cands), attackers, covered, unreachable, why != "" ? ", " : "", why,
    )
    return false
  }
  if unreachable > 0 {
    script_trace(s, step.id, .Note, "pull: skipped %d candidate(s) that would have cost the pile", unreachable)
  }
  c := run.cands[idx]
  run.pick = Script_Pick {
    set   = true,
    obj   = c.obj,
    pos   = c.pos,
    // Only a GROUP is a density pick. A lone monster is a nearest pick however it was scored, and the
    // per-rung tally on `script` has to stay honest to be worth printing.
    stage = catches > 1 ? .Density : .Nearest,
    pack  = catches,
  }
  s.pick_stage_counts[run.pick.stage] += 1
  return true
}

act_pull_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  // Any monster. Naming one is a rule ABOVE this, which is what "deal with that first" means in a list.
  script_set_cand_names(&s.script, "")
  step.scratch.phase = int(Pull_Phase.Scan)
  if script_consume_batch(ctx) {
    step.scratch.phase = int(Pull_Phase.Pick)
    return .Running
  }
  if !script_request_scan(ctx) {
    return .Failed
  }
  return .Running
}

act_pull_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  run := &s.script
  // STOP AT CAST RANGE. `kill` closes to melee because it is going to hit the thing; a pull only has to
  // be able to cast, and every extra step is walking INTO a group it is about to anger. Sidestep on,
  // because giving up on a blocked clump just to pick a worse one is how collecting turns into a stall.
  opts := Approach_Opts {
    stop_within = pull_cast_range(s, step),
    sidestep    = true,
  }

  for _ in 0 ..< len(Pull_Phase) {
    switch Pull_Phase(step.scratch.phase) {
    case .Scan:
      if script_consume_batch(ctx) {
        step.scratch.phase = int(Pull_Phase.Pick)
        continue
      }
      if !s.scan_job.active && !script_request_scan(ctx) {
        return .Failed
      }
      return .Running

    case .Pick:
      if !pull_pick(ctx, step) {
        return .Failed // nothing left to collect; the rule aborts and the list is re-read
      }
      step.scratch.phase = int(Pull_Phase.Approach)
      switch approach_start(ctx, step, opts) {
      case .Done:
        move_stop(s) // already in range - halt anyway, or the cast below is cancelled by a live walk
        step.scratch.phase = int(Pull_Phase.Lock)
        continue
      case .Failed:
        run.pick.set = false
        return .Failed
      case .Running:
      }
      return .Running

    case .Approach:
      switch approach_poll(ctx, step, opts) {
      case .Done:
        move_stop(s) // stand still for the cast
        step.scratch.phase = int(Pull_Phase.Lock)
        continue
      case .Failed:
        move_stop(s)
        return .Failed
      case .Running:
        return .Running
      }

    case .Lock:
      // THE SPLASH LANDS ON THE TARGET, so unlike aoe_roam this verb has to actually select it - and
      // after the walk rather than before, because the pick came off a batch that may be a second old
      // and the monster can have wandered, been dragged behind cover, or left the fence since.
      tpos, tok := tc_precompute_still_valid(s, run.pick.obj, run.pick.pos)
      if !tok || !auto_commit_pick(s, run.pick.obj, tpos, run.pick.stage, run.pick.pack) {
        run.pick.set = false
        step.scratch.phase = int(Pull_Phase.Scan) // it went away under us - look again
        return .Running
      }
      run.pick.pos = tpos
      auto_avoid_clear(s) // one-shot steer hint, consumed by a pick that stuck
      step.scratch.phase = int(Pull_Phase.Press)
      step.scratch.deadline = 0 // press on the very next poll
      continue

    case .Press:
      // ONE press, HELD ACROSS TICKS, then stand still. Both halves are load-bearing and both have bitten
      // every verb in this file at least once: a key that goes down and up inside one instant is down on
      // no frame at all (Neuz samples its key table once a frame), and finishing the moment it is down
      // hands the list back so the next walk starts ~20ms later and cancels the cast. See pull_hold_ns.
      if !step.scratch.flag {
        // THE GROUP DECIDES THE SKILL. A splash at a monster standing entirely alone buys nothing over
        // the faster single-target one, and collecting a big spawn is mostly single stragglers.
        raw := step.action.strs[0]
        if run.pick.pack <= 1 && script_arg(ctx, step.action.strs[1]) != "" {
          raw = step.action.strs[1]
        }
        key := script_arg(ctx, raw)
        if key == "" {
          script_trace(s, step.id, .Error, "pull: no splash key configured")
          return .Failed
        }
        vk, vok := vk_from_name(key)
        if !vok {
          script_trace(s, step.id, .Error, "pull: '%s' is not a key name", key)
          return .Failed
        }
        if !key_hold(s, vk) {
          return .Running // the key could not be posted; try again next tick
        }
        step.scratch.vk = vk
        step.scratch.deadline = ctx.now
        step.scratch.flag = true
        // Remember the TARGET's position, not ours - see the geometry note in pull_best. The radar draws
        // session.aoe_zones as fading rings, so this doubles as a live picture of what has been pulled.
        aoe_zone_record(s, run.pick.pos, ctx.now, PULL_MEMORY_NS)
        name, _ := read_mover_name(s, run.pick.obj)
        script_trace(s, step.id, .Note, "pull: %s on '%s' (catches %d idle)", key, name, run.pick.pack)
        return .Running
      }
      // Let go once the client has had time to sample the key down...
      if step.scratch.vk != 0 && ctx.now - step.scratch.deadline >= KEY_HOLD_NS {
        verb_press_release(ctx, step)
      }
      // ...but DO NOT FINISH YET. See pull_hold_ns.
      if ctx.now - step.scratch.deadline < pull_hold_ns(step) {
        return .Running
      }
      verb_press_release(ctx, step) // no-op unless cast is shorter than the hold
      run.pick.set = false
      return .Done
    }
  }
  return .Running
}

act_pull_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if Pull_Phase(step.scratch.phase) == .Approach {
    move_stop(ctx.session)
  }
  verb_press_release(ctx, step)
}

// --- the painted lane ---------------------------------------------------------------------------

// sweep_tick already answers exactly the question a block needs: `handled` means "I own this tick"
// (erasing paint, settling, hopping forward), and false means "your turn - work the circle I am
// standing in". So the block is a thin poll over it:
//
//   Running - the lane is driving; nothing else should happen this tick
//   Done    - it handed back, so the chart falls through to its in-range pick
//   Failed  - the lane is finished or was cleared, which ends the sweep chart
//
// This is the one place the migration REHOSTS rather than rewrites: the lane's erase/settle/hop logic
// is self-contained and had no business being reimplemented as nodes. What changes is who calls it -
// a block the chart owns, instead of a branch near the top of auto_tick.
act_sweep_lane_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  if !ctx.session.sweep_on {
    return .Failed // no lane armed - `sweep to <x,z>` paints one
  }
  return .Running
}

act_sweep_lane_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  if !s.sweep_on {
    return .Failed // finished, or cleared out from under us
  }
  if sweep_tick(s, ctx.now) {
    return .Running
  }
  return .Done
}

act_sweep_lane_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  s := ctx.session
  if s.sweep_walking {
    move_stop(s)
    s.sweep_walking = false
  }
}

// --- event implementations ---------------------------------------------------------------------

ev_always :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return true
}

ev_never :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return false
}

// --- availability predicates ---------------------------------------------------------------------

avail_attached :: proc(session: ^Session) -> (bool, string) {
  if !session.attached || session.ptr_size != 4 {
    return false, "needs a 32-bit Neuz attached"
  }
  return true, ""
}

// Everything a replay needs before it may touch the client's UI. `wndpress on` is in here rather than
// left to fail at the first press because it is a DELIBERATE opt-in, not a missing pin: a chart that
// needs it should say so when it is checked, not stop halfway through an NPC dialog.
avail_npc_run :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  if session.layout.wndroot_rva == 0 || session.layout.wnd_notify_slot == 0 {
    return false, "needs the window tree - run 'findwnd' (or 'setup <name>')"
  }
  if session.layout.wnd_frame_slot == 0 {
    return false, "needs a per-frame vtable slot - run 'wndprobe' once"
  }
  if !session.wnd_press_on {
    return false, "driving the client's UI is off - 'wndpress on'"
  }
  return true, ""
}

avail_moveto :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  if !moveto_configured(session) {
    return false, "needs the move offsets - run 'findmove' (or 'setup <name>')"
  }
  return true, ""
}

avail_jump :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  if !jump_configured(session) {
    return false, "needs sendactmsg_rva/actmover_off/jump_msg - run 'findmove'"
  }
  return true, ""
}

avail_move_and_jump :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_moveto(session); !ok {
    return false, why
  }
  return avail_jump(session)
}

// The tile-window mover gather (radar_gather_movers) needs the landscape object arrays.
avail_movers :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  L := session.layout
  if L.landobj_off == 0 || L.land_off == 0 || L.landwidth_off == 0 {
    return false, "needs the landscape offsets - run 'setup <name>' (worldscan)"
  }
  return true, ""
}

avail_players :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_movers(session); !ok {
    return false, why
  }
  if !prop_gate_ready(session) {
    return false, "can't tell players from monsters without the species gate - run 'findprop'"
  }
  return true, ""
}

avail_aggro :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_movers(session); !ok {
    return false, why
  }
  if session.layout.objid_off == 0 || session.layout.iddest_off == 0 {
    return false, "needs objid_off/iddest_off - run 'setup <name>' (findsettarget)"
  }
  return true, ""
}

// READING the window tree, which is a strictly smaller ask than driving it: `wndpress on` and the
// per-frame slot are what a PRESS needs (avail_npc_run), and a condition presses nothing. So a chart
// that only watches for a dialog runs with the UI opt-in still off.
avail_window_tree :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  if session.layout.wndroot_rva == 0 {
    return false, "needs the window tree - run 'findwnd' (or 'setup <name>')"
  }
  return true, ""
}

// --- movement + combat actions ---------------------------------------------------------------------

// A script owns movement. Handing steering to the auto-brain is what `farm` / `sweep_to` are FOR, so
// every other movement block refuses while auto is running rather than fighting it for the character.
script_movement_ok :: proc(ctx: ^Behaviour_Context, what: string) -> bool {
  if !ctx.session.auto_on {
    return true
  }
  fmt.printf(
    "\n[script] '%s' needs the auto-farm off (it steers the character too).\n  fix: 'auto off' before the script, or wrap the farming in a 'farm ... until <event>' block.\n",
    what,
  )
  fmt.print("memscan> ")
  return false
}

act_walk_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return act_walk_common(ctx, step, "walk_to", false)
}

// The same walk, aimed by an OFFSET from wherever the character is standing when the block starts. Shares
// act_walk_poll and act_walk_exit unchanged - the destination is resolved to a world point here, so
// everything downstream (progress watchdog, stuck posting, move_stop on exit) is identical.
act_walk_by_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return act_walk_common(ctx, step, "walk_by", true)
}

@(private = "file")
act_walk_common :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, block: string, relative: bool) -> Step_Status {
  if !script_movement_ok(ctx, block) {
    return .Failed
  }
  ppos, pok := read_player_pos(ctx.session)
  if !pok {
    return .Failed
  }
  cx, cz, cok := script_action_coord(ctx, step, 0)
  if !cok {
    return .Failed
  }
  // Y comes from the player either way: the walk is horizontal and the client owns the ground height.
  dest := [3]f32{cx, ppos[1], cz}
  if relative {
    dest[0] += ppos[0]
    dest[2] += ppos[2]
  }
  if !write_dest_pos(ctx.session, ppos, dest) {
    return .Failed // refused (an avoid(!) fence zone) or the player couldn't be resolved
  }
  remote_send_snapshot(ctx.session) // so other clients see a walk, not a teleport
  walk_watch_arm(ctx, &step.scratch, ppos, dest)
  return .Running
}

act_walk_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  ppos, pok := read_player_pos(ctx.session)
  if !pok {
    return .Running // transient read failure - keep walking
  }
  d := engine.dist_horizontal(ppos, step.scratch.wp)
  if d <= SWEEP_ARRIVE {
    return .Done
  }
  progress := walk_watch_poll(ctx, &step.scratch, ppos)
  switch progress {
  case .Moving:
    return .Running
  case .Disarmed:
    walk_watch_reaim(ctx, &step.scratch, ppos) // not an obstacle - the destination was taken off us
    return .Running
  case .Jammed, .Adrift:
  // below
  }
  // ONE free rung before failing, the same nudge-and-jump a route leg gets. A walk has no ladder here
  // because it has nowhere else to try - but re-stating the destination and clearing the step or ledge
  // under us is what fixes most of these, and at a jam's ~0.7s it is cheaper than the failure was.
  if step.scratch.walk_nudges == 0 {
    walk_watch_nudge(ctx, &step.scratch, ppos)
    act_jump_start(ctx, step)
    script_trace(ctx.session, step.id, .Note, "walk_to: %s, %.0f units short - nudge and jump", walk_stall_reason(progress), d)
    return .Running
  }
  // Give up on this leg, and say so as a FAILURE. It used to report Done - "moving on" - which meant
  // a step sequence `1. walk to the spot  2. press f2` pressed f2 having never arrived, and nothing
  // downstream could tell the two apart. A failed step aborts its rule and the list re-reads from the
  // top, which is the right shape: whatever comes after a walk is written on the assumption that the
  // walk happened.
  //
  // `patrol` does NOT come through here. A route leg has somewhere specific to be and a recovery
  // ladder to get there - see act_patrol_poll, which is where the interesting version of this lives.
  behaviour_raise(ctx.session, .Stuck, Behaviour_Signal{at = ctx.now, num = f64(d)})
  fmt.printf("\n[script] walk_to: %s, %.0f units short - giving up on this leg.\n", walk_stall_reason(progress), d)
  fmt.print("memscan> ")
  script_trace(ctx.session, step.id, .Warn, "walk_to: %s, %.0f units short", walk_stall_reason(progress), d)
  return .Failed
}

// Halt the walk on ANY exit - arrival, `script stop`, an interrupt, a detach. This is the phase the
// old hardcoded modes never had, and it is exactly why stopping a script stops the character instead
// of letting it drift to the waypoint.
act_walk_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  move_stop(ctx.session)
}

act_jump_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  ret, ok := remote_send_actmsg(ctx.session, ctx.session.layout.jump_msg)
  if !ok {
    return .Failed
  }
  if ret == 1 {
    ctx.session.jump_fired_at = ctx.now // radar dot-hop animation
    remote_send_playermoved(ctx.session) // broadcast so others see it
  }
  // A refused jump (airborne / casting / sitting) is not a script error - the client's own guards
  // said no, which is normal mid-combat. Report Done either way.
  return .Done
}

act_jump_to_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return act_jump_dir_common(ctx, step, "jump_to", false)
}

// The offset twin, same relationship walk_by has to walk_to.
act_jump_by_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  return act_jump_dir_common(ctx, step, "jump_by", true)
}

@(private = "file")
act_jump_dir_common :: proc(ctx: ^Behaviour_Context, step: ^Script_Step, block: string, relative: bool) -> Step_Status {
  if !script_movement_ok(ctx, block) {
    return .Failed
  }
  ppos, pok := read_player_pos(ctx.session)
  if !pok {
    return .Failed
  }
  cx, cz, cok := script_action_coord(ctx, step, 0)
  if !cok {
    return .Failed
  }
  dest := [3]f32{cx, ppos[1], cz}
  if relative {
    dest[0] += ppos[0]
    dest[2] += ppos[2]
  }
  if !write_dest_pos(ctx.session, ppos, dest) {
    return .Failed
  }
  remote_send_snapshot(ctx.session)
  return act_jump_start(ctx, step) // walking + jumping = a directional jump
}

act_target_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  names := parse_target_names(script_arg(ctx, step.action.strs[0]))
  res, _, _, _, _ := tc_select(ctx.session, names[:], false)
  #partial switch res {
  case .AnchorFail, .WriteFail:
    return .Failed
  }
  // NoCandidates / AllOnCooldown are ordinary conditions (nothing nearby right now), not errors -
  // a script gates on mob_in_range if it cares.
  return .Done
}

// --- farm (hands steering to the auto-brain) --------------------------------------------------------

act_farm_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  spec := strings.trim_space(script_arg(ctx, step.action.strs[0]))
  cmd := spec == "" ? "auto" : fmt.tprintf("auto %s", spec)
  // Routed through the REPL rather than reimplemented: cli_auto owns the arming semantics (starts
  // paused, the F10 re-arm spec, the name parsing, the printed summary) and duplicating any of that
  // here is how the two would drift. NOTE: execute_line frees the temp allocator on the way out, so
  // nothing temp-allocated may be read after this call.
  if s.exec_line != nil {
    s.exec_line(&s.eng, cmd)
  }
  s.script.auto_owned = true
  return .Running
}

act_farm_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  // The `until` event is checked by the walker before this. Without one, the block ends when auto
  // turns itself off (its own 'timer' / 'kills' quota, or F10).
  if !ctx.session.auto_on {
    return .Done
  }
  return .Running
}

act_farm_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if ctx.session.script.auto_owned {
    auto_stop(ctx.session)
    ctx.session.script.auto_owned = false
  }
}

// --- sweep ---------------------------------------------------------------------------------------

act_sweep_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  if s.sweep_on {
    return .Failed // a lane is already armed; two routes would fight
  }
  if s.layout.attack_range <= 0 {
    return .Failed // attack_range IS the brush width
  }
  world, _, ppos, aok := tc_resolve_anchors(s)
  if !aok {
    return .Failed
  }
  cx, cz, cok := script_action_coord(ctx, step, 0)
  if !cok {
    return .Failed
  }
  wip: Sweep_Wip
  defer sweep_wip_free(&wip)
  sweep_wip_begin(&wip, ppos)
  sweep_wip_extend(s, world, &wip, cx, cz, ppos[1])
  if !sweep_arm(s, &wip) {
    return .Failed // too short, or blocked right at the start (sweep_arm printed why)
  }
  // Hand steering to the auto-brain, exactly like `farm`. NOTE this predates the rule-list cutover, when
  // `auto` was a tick function and turning it on from a block was coherent. `auto` is a BEHAVIOUR now, so
  // this line starts a second one and rules_begin replaces the run that contains this very step. Left as
  // it is rather than half-fixed here: `farm` has the identical problem and the two want one answer.
  // A lane painted on the radar does not come through here - see the `lane_painted` condition.
  if !s.auto_on {
    if s.exec_line != nil {
      s.exec_line(&s.eng, "auto")
    }
    s.script.auto_owned = true
  }
  return .Running
}

act_sweep_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  if !ctx.session.sweep_on {
    return .Done // sweep_finish cleared it - the lane is swept
  }
  return .Running
}

act_sweep_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if ctx.session.sweep_on {
    sweep_clear(ctx.session) // also halts an in-flight hop
  }
  if ctx.session.script.auto_owned {
    auto_stop(ctx.session)
    ctx.session.script.auto_owned = false
  }
}

// --- misc actions ------------------------------------------------------------------------------------

// The visual half lives in alert.odin; this is only the argument unpacking. The beep is a flag rather
// than a separate block because "make sure I notice this" is one intent, and splitting it across two
// nodes would mean every alert that matters is two nodes.
act_alert_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  message := script_arg(ctx, step.action.strs[0])
  severity, ok := alert_severity_from_name(step.action.strs[1])
  if !ok && step.action.strs[1] != "" {
    // Not fatal: an alert that argues about its own colour is worse than one that shows up in amber.
    script_trace(ctx.session, script_current_node(ctx), .Warn, "unknown severity '%s' - using warn", step.action.strs[1])
  }
  alert_show(ctx.session, severity, message, i64(step.action.nums[0] * 1e9), step.action.nums[1] != 0)
  rl.PlaySound(ctx.session.alert_sound)
  return .Done
}

act_alert_clear_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  alert_clear(ctx.session)
  return .Done
}

// Freeze the RUN, not "the auto-farm". Those were two different things while auto had a mode of its
// own; now that auto is a chart, the only thing there is to pause is the chart, and the transport's
// play button is what resumes it. That makes `on inv_full -> pause` mean "stop and wait for me".
act_pause_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  run := &ctx.session.script
  if !run.active {
    return .Done
  }
  run.paused = true
  fmt.printf("\n[script] paused - press play (or 'script resume') to carry on\n")
  fmt.print("memscan> ")
  return .Done
}

act_run_cmd_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  s := ctx.session
  if s.exec_line != nil {
    s.exec_line(&s.eng, step.action.strs[0])
  }
  return .Done
}

// --- npc_run ------------------------------------------------------------------------------------
//
// The one block that replays a RECORDING rather than doing a fixed thing. What happens lives in the
// .npc file (interaction.odin); this is only the part that drives it.
//
// WHY IT POLLS RATHER THAN LOOPING INSIDE start. An interaction is seconds long - most of it is spent
// waiting on server round trips - and a chart sitting inside one could not be interrupted by anything
// above it. A step per tick means the rule list keeps arbitrating throughout, so a monster attacking
// mid-dialog still wins. scratch.phase is the cursor into the interaction and scratch.deadline is the
// current wait's clock; both survive suspension (Rule_Frame.entered), which is what makes a preempted
// npc_run RESUME its dialog rather than start it again from the top.
act_npc_run_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_arg(ctx, step.action.strs[0])
  if name == "" {
    return .Failed
  }
  interaction, ok := interaction_cached(ctx.session, name)
  if !ok {
    return .Failed
  }
  step.scratch.phase = 0
  step.scratch.deadline = 0
  // An empty recording is not a failure - it is a recording of nothing, and the chart carries on.
  if len(interaction.steps) == 0 {
    return .Done
  }
  return .Running
}

// Both of these walk the whole window tree, which allocates a few hundred nodes with their titles and
// child arrays - and poll does it on every 20ms tick for as long as a wait lasts. That is safe without
// anything special here ONLY because behaviour_tick already points context.temp_allocator at the
// machine's own arena and resets it once per tick (behaviour.odin). Do NOT call behaviour_scratch again
// from inside a block: it free_alls, and mid-tick that would pull the arena out from under the sense
// pass and the rule walker.
act_npc_run_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  interaction, ok := interaction_cached(ctx.session, script_arg(ctx, step.action.strs[0]))
  if !ok {
    return .Failed
  }
  if step.scratch.phase >= len(interaction.steps) {
    return .Done
  }
  current := interaction.steps[step.scratch.phase]

  advance :: proc(step: ^Script_Step) -> Step_Status {
    step.scratch.phase += 1
    step.scratch.deadline = 0
    return .Running
  }

  switch current.kind {
  case .Wait_Window:
    // The deadline is armed on the FIRST tick that reaches this wait, not when the block started, so
    // an interaction with six waits gives each of them the full timeout.
    timeout := step.action.nums[0] > 0 ? step.action.nums[0] : INTERACTION_WAIT_DEFAULT
    if step.scratch.deadline == 0 {
      step.scratch.deadline = ctx.now + script_secs_ns(timeout)
    }
    if interaction_wait_satisfied(ctx.session, current) {
      return advance(step)
    }
    if ctx.now >= step.scratch.deadline {
      script_trace(
        ctx.session,
        step.id,
        .Note,
        "npc_run: '%s' never %s - the step before it did not do what it did when this was recorded",
        current.scope,
        INTERACTION_WAIT_NAMES[current.wait],
      )
      return .Failed
    }
    return .Running
  case .Wait_Time:
    if step.scratch.deadline == 0 {
      step.scratch.deadline = ctx.now + script_secs_ns(current.seconds)
    }
    if ctx.now < step.scratch.deadline {
      return .Running
    }
    return advance(step)
  case .Menu, .Press, .Select, .Check, .Close:
    if !interaction_step_run(ctx.session, interaction, current, false) {
      return .Failed
    }
    return advance(step)
  }
  return .Failed
}

// Nothing to undo in the client - a dialog left open by an aborted interaction cannot be closed
// reliably, and pressing something to close it would be a guess. This only resets the cursor, so a
// step that is entered again starts the interaction from the top rather than mid-dialog.
act_npc_run_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  step.scratch.phase = 0
  step.scratch.deadline = 0
}

// --- event implementations (Stage 2) ------------------------------------------------------------------

ev_kills_arm :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) {
  st.base_i64 = i64(ctx.session.auto_count)
}

ev_kills :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return i64(ctx.session.auto_count) - st.base_i64 >= i64(ev.nums[0])
}

ev_kills_of_arm :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) {
  st.base_i64 = i64(script_kills_of(&ctx.session.script, script_arg(ctx, ev.strs[0])))
}

ev_kills_of :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return i64(script_kills_of(&ctx.session.script, script_arg(ctx, ev.strs[0]))) - st.base_i64 >= i64(ev.nums[0])
}

ev_elapsed :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return ctx.now - st.armed_at >= i64(ev.nums[0] * 60 * 1e9)
}

// --- reading a variable -----------------------------------------------------------------------------
//
// Stateless: no `arm`, because there is no baseline to take. Unlike `kills` or `elapsed`, "what does dir
// hold" is a question about right now and means the same thing asked from anywhere in the chart.

// NUMERIC WHEN BOTH SIDES ARE NUMBERS, text otherwise. That split is what makes one block serve both
// jobs honestly: `var_is count 5` still matches a counter that `add` left holding "5" (or "5.0"), while
// `var_is dir D` compares the two words. Text compares ignoring case, because the thing stored is
// normally something you also typed somewhere else and "D" vs "d" is not a distinction anybody means.
//
// An UNSET variable equals nothing at all, not even "" - use `not var_is` for "it is not D yet".
ev_var_is :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  got, ok := engine.session_var_get(&ctx.session.eng, script_var_name_of(ev.strs[0]))
  if !ok {
    return false
  }
  want := script_arg(ctx, ev.strs[1])
  got, want = strings.trim_space(got), strings.trim_space(want)
  if a, aok := strconv.parse_f64(got); aok {
    if b, bok := strconv.parse_f64(want); bok {
      return a == b
    }
  }
  return strings.equal_fold(got, want)
}

ev_var_above :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return script_var_number(ctx, ev.strs[0]) > ev.nums[0]
}

ev_var_below :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return script_var_number(ctx, ev.strs[0]) < ev.nums[0]
}

// Reads the sense Board rather than re-walking the inventory: the sense layer already paid for it
// this tick, on its own throttle (see SENSES in behaviour.odin).
ev_inv_full :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return engine.board_has(ctx.board, Behaviour_Event.Inv_Full)
}

ev_focus_lost :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return engine.board_has(ctx.board, Behaviour_Event.Focus_Lost)
}

ev_stuck :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return engine.board_has(ctx.board, Behaviour_Event.Stuck)
}

// THE HAND-OPERATED TRIGGER: is a key on your own keyboard down right now? Every other condition asks
// the game something; this one asks you, which is what lets a behaviour sit there fully armed and do
// the thing only when you say so - a panic rule, a "buff me now" rule, a rule you are still testing.
//
// It reads the PHYSICAL key state (GetAsyncKeyState, the same read the hotkey watcher uses), so:
//   - it is true whichever window has focus, including none of ours;
//   - it needs no attach, so it works offline, in the editor, exactly as it will live;
//   - the game sees the same keystroke. There is no swallowing it - pick a key the game does not use.
//
// LEVEL, NOT AN EDGE. It answers "the key is down", and the rule's own once/while flag turns that into
// either meaning: `once` fires one time per press and re-arms when you let go (Condition_State.latched
// against a condition that has genuinely gone false), which is what "when I press F8" means; `while`
// runs for precisely as long as you hold it, which is what a hold-to-do-this rule wants. An event that
// reported only the down EDGE would make the second impossible - a `while` rule on it would be cut off
// one tick after it started - and it would buy nothing for the first, because the latch is already
// exactly that.
//
// Sampled on the 20ms watcher tick, so a tap shorter than that can slip past. Not a real limit for a
// key a human presses, but it is the first thing to suspect if a trigger seems to miss.
ev_key_pressed :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  vk, ok := vk_from_name(script_arg(ctx, ev.strs[0]))
  if !ok {
    return false // the linter names an unparseable key; at run time it is simply never pressed
  }
  return engine.hotkey_key_down(vk)
}

// Read directly rather than off the sense board: a ladder chart asks this between two steps of the
// SAME tick (lock_target then the fight loop), and the board is only refreshed once per tick, so a
// board read would answer with the state from before the lock.
ev_focus_live :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  focus, ok := read_focus_ptr(ctx.session)
  return ok && focus != 0 && focus_obj_live(ctx.session, focus)
}

ev_picked :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return ctx.session.script.pick.set
}

// Did the mob we picked actually DIE, as opposed to being deselected? Asked after hold_target reports
// the target gone, and it is what stops a stray Esc from being counted as a kill. Same test auto used:
// the object is freed / no longer selectable, or its HP has reached zero.
ev_target_died :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  run := &s.script
  if !run.pick.set {
    return false
  }
  if !focus_obj_live(s, run.pick.obj) {
    return true
  }
  if hp, ok := read_mob_hp(s, run.pick.obj); ok && hp <= 0 {
    return true
  }
  return false
}

ev_target_within :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  focus, fok := read_focus_ptr(s)
  if !fok || focus == 0 || !focus_obj_live(s, focus) {
    return false
  }
  ppos, pok := read_player_pos(s)
  tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off))
  if !pok || !tok {
    return false
  }
  r := f32(ev.nums[0])
  if r <= 0 {
    _, r = pick_ranges(s)
  }
  return engine.dist_horizontal(ppos, tpos) <= r
}

// Rolled fresh on every ask, deliberately NOT in `arm`. The chart shapes that use it - a .Branch
// choosing whether to take the scenic route this pass - visit it once per pass, so a per-ask roll is
// what "40% of the time" means. (.Branch arms once and then only calls `fired`, which is exactly the
// behaviour this needs.)
ev_chance :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  pct := ev.nums[0]
  if pct <= 0 {
    return false
  }
  if pct >= 100 {
    return true
  }
  return f64(lookalive_rand_f32(0, 100)) < pct
}

ev_penya_at :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return ctx.session.penya_last >= i64(ev.nums[0])
}

ev_hp_below :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  player := read_ptr_at(s.proc_info.handle, s.proc_info.base + s.layout.player_rva, engine.Value_Type.U32)
  if player == 0 {
    return false
  }
  hp, ok := read_mob_hp(s, player)
  if !ok {
    return false
  }
  // maxHP is the field right after currentHP (see the hp_off note in flyff.odin).
  maxv, mok := engine.read_value(s.proc_info.handle, player + uintptr(s.layout.hp_off + 4), .I32)
  if !mok {
    return false
  }
  maxhp := i64(i32(engine.value_as_u64(.I32, maxv)))
  if maxhp <= 0 {
    return false
  }
  return f64(hp) * 100.0 / f64(maxhp) < ev.nums[0]
}

// --- mover-gathering events ------------------------------------------------------------------------
// All four share one bounded, camera-independent gather (radar_gather_movers - the same one the radar
// runs at 30fps), throttled here and pointed at the behaviour machine's own arena so the watcher tick
// never accumulates temp allocations. See behaviour_scratch.

EV_MOVER_POLL_NS :: i64(500_000_000)
EV_MOVER_RADIUS_MAX :: f32(200)

// Uses context.temp_allocator, which behaviour_tick has already pointed at the machine's own arena
// for the whole tick (see behaviour_scratch) - so the per-tile scratch inside radar_gather_movers is
// reclaimed with everything else at the top of the next tick, instead of accumulating forever on a
// thread that has no free_all boundary.
script_gather_movers :: proc(ctx: ^Behaviour_Context, radius: f32, filter: []string) -> []Radar_Blip {
  s := ctx.session
  world, player, ppos, ok := tc_resolve_anchors(s)
  if !ok {
    return nil
  }
  propbase, player_ai := radar_prop_ctx(s, player)
  blips := make([dynamic]Radar_Blip, context.temp_allocator)
  cache := make(map[uintptr]Radar_Name_Entry, 16, context.temp_allocator)
  r := clamp(radius, 1, EV_MOVER_RADIUS_MAX)
  radar_gather_movers(s, world, player, propbase, player_ai, ppos[0], ppos[2], r, &blips, filter, &cache, ctx.now)
  if len(filter) == 0 {
    return blips[:]
  }
  // ACTUALLY APPLY THE FILTER. radar_gather_movers does not: it keeps every mover and only marks
  // whether the name matched, because its first caller was the RADAR, which dims a non-match rather
  // than dropping it. A script asking "is one of THESE nearby" means the question literally, and a
  // caller that forgot to check the mark got "is ANY monster nearby" with no hint that it had - which
  // is exactly what happened to mob_in_range, so every named behaviour fired its boss rule on trash.
  // Filtering here rather than at each call site means the next block to use this cannot repeat it.
  kept := make([dynamic]Radar_Blip, 0, len(blips), context.temp_allocator)
  for b in blips {
    if (b.kind == .Monster || b.kind == .Unclassified) && !b.name_match {
      continue
    }
    append(&kept, b)
  }
  return kept[:]
}

// Throttle gate: these cost a real enumeration, so they answer from the last result between polls.
script_mover_due :: proc(ctx: ^Behaviour_Context, st: ^Event_State) -> bool {
  if ctx.now < st.next_poll {
    return false
  }
  st.next_poll = ctx.now + EV_MOVER_POLL_NS
  return true
}

ev_mob_in_range :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0 // hold the last verdict until the next poll is due
  }
  radius := f32(ev.nums[0])
  if radius <= 0 {
    radius = ctx.session.layout.attack_range
  }
  names := parse_target_names(script_arg(ctx, ev.strs[0]))
  hit := false
  for b in script_gather_movers(ctx, radius, names[:]) {
    if b.kind != .Monster && b.kind != .Unclassified {
      continue
    }
    // The name filter is applied by script_gather_movers itself - see the note there for why it has to
    // be, and what it cost when it was not.
    // AGREE WITH THE PICKER about what it has given up on. This condition is almost always the WHEN of
    // a `kill` rule, so answering "yes" about a monster the picker will refuse means the rule wins the
    // list and then fails, every tick, forever - and everything below it (patrol, most of all) never
    // runs again. See tc_obj_given_up_on, including why the recent-pick cooldown is NOT part of this.
    // The reach gate is not consulted either: a WHEN is asked at tick rate and a raycast per candidate
    // is not affordable, so RULE_ABORT_BACKOFF_NS is what covers the unreachable case.
    if tc_obj_given_up_on(ctx.session.auto_blocked[:], b.obj, ctx.now) {
      continue
    }
    hit = true
    break
  }
  st.base_i64 = hit ? 1 : 0
  return hit
}

ev_no_mob_in_range :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0
  }
  clear_ := true
  for b in script_gather_movers(ctx, f32(ev.nums[0]), nil) {
    if b.kind == .Monster || b.kind == .Unclassified {
      clear_ = false
      break
    }
  }
  st.base_i64 = clear_ ? 1 : 0
  return clear_
}

ev_player_near :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0
  }
  hit := false
  for b in script_gather_movers(ctx, f32(ev.nums[0]), nil) {
    if b.kind == .Player {
      hit = true
      break
    }
  }
  st.base_i64 = hit ? 1 : 0
  return hit
}

ev_player_named_near :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0
  }
  want := script_arg(ctx, ev.strs[0])
  hit := false
  for b in script_gather_movers(ctx, f32(ev.nums[0]), nil) {
    if b.kind != .Player {
      continue
    }
    if nm, ok := read_mover_name(ctx.session, b.obj); ok && nm == want {
      hit = true
      break
    }
  }
  st.base_i64 = hit ? 1 : 0
  return hit
}

// How many monsters within <radius> have their m_idDest pointing at us, and how many do not.
//
// ONE WALK FOR BOTH HALVES, because `aggro` and `free_mobs` are the two sides of an AoE farm's phase
// switch and asking them separately would read the same movers twice per poll for no reason. The
// `given_up_on` filter is applied to the IDLE side only - see ev_free_mobs for why it has to be there
// and why it must not be on the attacking side.
@(private = "file")
ev_aggro_census :: proc(ctx: ^Behaviour_Context, radius_arg: f64) -> (on_me: int, idle: int, ok: bool) {
  my_id, idok := read_player_objid(ctx.session)
  if !idok || my_id == 0 {
    return 0, 0, false
  }
  radius := f32(radius_arg)
  if radius <= 0 {
    radius = EV_MOVER_RADIUS_MAX
  }
  for b in script_gather_movers(ctx, radius, nil) {
    if b.kind != .Monster && b.kind != .Unclassified {
      continue
    }
    if mob_targets_player(ctx.session, b.obj, my_id) {
      on_me += 1
      continue
    }
    if tc_obj_given_up_on(ctx.session.auto_blocked[:], b.obj, ctx.now) {
      continue
    }
    idle += 1
  }
  return on_me, idle, true
}

ev_aggro :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0 // hold the last verdict until the next poll is due
  }
  on_me, _, ok := ev_aggro_census(ctx, ev.nums[0])
  // 0 and 1 both mean "at least one" - the argument was added after the condition, and every behaviour
  // written before it says `aggro 30` with nothing in the second slot.
  want := max(1, int(ev.nums[1]))
  hit := ok && on_me >= want
  st.base_i64 = hit ? 1 : 0
  return hit
}

// The complement: monsters that are NOT coming for us yet, which in an AoE farm is "how much is left to
// collect". Going false is what tells a rule list the zone has been picked clean.
//
// IT MUST AGREE WITH THE PICKER about what has been given up on, which is why ev_aggro_census applies
// tc_obj_given_up_on. This condition is the WHEN of the `pull` rule; answering "yes" about monsters the
// picker will refuse means the rule wins the list, `pull` fails, the list re-reads and picks the same
// winner - forever. That is the starvation livelock, and ev_mob_in_range carries the same filter for
// the same reason. The reach gate is deliberately NOT consulted (a WHEN is asked at tick rate and a
// raycast per candidate is not affordable); RULE_ABORT_BACKOFF_NS plus a lower rule is what covers it.
//
// The filter is on the IDLE side only. A monster hitting us is a fact about the world, not a picker
// verdict - a blacklisted one still has to be cleared, so `aggro` has to keep counting it.
ev_free_mobs :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  if !script_mover_due(ctx, st) {
    return st.base_i64 != 0
  }
  _, idle, ok := ev_aggro_census(ctx, ev.nums[1])
  want := max(1, int(ev.nums[0]))
  hit := ok && idle >= want
  st.base_i64 = hit ? 1 : 0
  return hit
}

// --- press_key ------------------------------------------------------------------------------------

avail_press_key :: proc(session: ^Session) -> (bool, string) {
  if !session.attached {
    return false, "needs a Neuz attached"
  }
  if _, ok := game_window(session); !ok {
    return false, "can't find the game's main window to post keys to (is it minimised to tray?)"
  }
  return true, ""
}

// Complain once, in the one shape all three key blocks want. Split out because a bad key name is a
// FILE-level mistake (it parsed, the chart drew, and it only turns out to be nonsense at run time),
// so the message has to name the block that carries it rather than just say "bad key".
// Complain once, in the one shape all three key blocks want. Split out because a bad key name is a
// FILE-level mistake (it parsed, the chart drew, and it only turns out to be nonsense at run time),
// so the message has to name the block that carries it rather than just say "bad key".
//
// It traces as well as printing, and that pairing is the entire reason a chart like Circle_jump looked
// like it never started: this message WAS being produced, to a console nobody editing a graph is looking
// at. Both spellings are shown when the argument was a variable, because "'D' isn't a key name" and
// "'@dir' isn't a key name" send you to very different places.
@(private = "file")
key_name_failed :: proc(ctx: ^Behaviour_Context, block: string, raw: string, expanded: string) -> Step_Status {
  shown := expanded == raw ? raw : fmt.tprintf("%s -> '%s'", raw, expanded)
  fmt.printf("\n[script] %s: '%s' isn't a key name (try 1-9, a-z, f1-f12, space, enter).\n", block, shown)
  fmt.print("memscan> ")
  script_trace(ctx.session, script_current_node(ctx), .Error, "%s: '%s' isn't a key name", block, shown)
  return .Failed
}

act_press_key_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_arg(ctx, step.action.strs[0])
  vk, ok := vk_from_name(name)
  if !ok {
    return key_name_failed(ctx, "press_key", step.action.strs[0], name)
  }
  // Through key_hold rather than key_post: exit below is what normally releases it, and registering
  // the hold means the run-level release-all still catches it if exit somehow never runs.
  if !key_hold(ctx.session, vk) {
    return .Failed
  }
  step.scratch.started_at = ctx.now
  step.scratch.vk = vk // exit releases THIS key, not whatever the argument resolves to later
  step.scratch.flag = true // the key is DOWN - exit must release it (see keys.odin)
  return .Running
}

act_press_key_poll :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  if ctx.now - step.scratch.started_at < KEY_HOLD_NS {
    return .Running
  }
  return .Done // exit releases it - one place, so completion and abort behave identically
}

// Release on EVERY exit path: completion, `script stop`, an interrupt, a detach. A key left down
// would keep firing whatever it is bound to with nothing left running to stop it.
act_press_key_exit :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) {
  if !step.scratch.flag {
    return
  }
  key_release(ctx.session, step.scratch.vk)
  step.scratch.flag = false
}

// --- key_down / key_up ------------------------------------------------------------------------------
//
// The held pair, and the one place in the block catalog where an action deliberately leaves something
// switched on behind it. press_key cannot express "walk forward for as long as this loop runs" or
// "hold the attack key while the target lives": its down/up are 45ms apart and both inside one step.
// So key_down puts the key down and RETURNS, and every later step runs with it still down.
//
// That is why neither block has an `exit`. An exit here would release the key the instant the step
// finished, which is exactly the behaviour these exist to avoid. The release contract moves up to the
// run instead - script_teardown and script_reset call keys_release_all, and so does on_detach - so a
// chart that is stopped mid-hold, or that simply forgets its key_up, still lets go. See keys.odin.

act_key_down_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_arg(ctx, step.action.strs[0])
  vk, ok := vk_from_name(name)
  if !ok {
    return key_name_failed(ctx, "key_down", step.action.strs[0], name)
  }
  if !key_hold(ctx.session, vk) {
    return .Failed
  }
  script_trace(ctx.session, step.id, .Step, "holding '%s' down", name)
  return .Done
}

// Reports Done even when the post fails. This is the block an author reaches for to GUARANTEE a key is
// let go, often on an escape path, and a failed post means the window is already gone - failing the
// step there would abort the run (or take a fail edge) over a key that is provably no longer held.
act_key_up_start :: proc(ctx: ^Behaviour_Context, step: ^Script_Step) -> Step_Status {
  name := script_arg(ctx, step.action.strs[0])
  vk, ok := vk_from_name(name)
  if !ok {
    return key_name_failed(ctx, "key_up", step.action.strs[0], name)
  }
  key_release(ctx.session, vk)
  script_trace(ctx.session, step.id, .Step, "let go of '%s'", name)
  return .Done
}

// --- target / position events -----------------------------------------------------------------------

// The SELECTED mob's HP as a percentage. Same shape as ev_hp_below but anchored on m_pObjFocus, so a
// boss fight can end on "it died" rather than a fixed timer. Reports false with nothing selected,
// which is what makes `while not target_hp_below 1` terminate when the mob despawns.
// Is a straight walk to the SELECTED monster clear? The same oracle the reach gate uses to filter
// candidates (terrain attribute grid + collider boxes), asked about the thing you already have selected
// rather than about a list you are choosing from - which is what makes it usable as a branch: "walk to
// it if you can, otherwise skip it" is a decision a chart wants to make out loud.
//
// Polled, not latched, and that is on purpose: what is in the way changes as you and it move, so the
// answer is about NOW. Reads a few pages of game memory, so keep it off a hot loop's every tick if the
// chart can gate it behind something cheaper.
ev_target_reachable :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  focus, ok := read_focus_ptr(s)
  if !ok || focus == 0 || !focus_obj_live(s, focus) {
    return false // nothing selected is not "reachable" - `not target_reachable` would then be true,
    // which reads as "something is in the way" and would be a lie. Gate on focus_live first.
  }
  world, _, ppos, aok := tc_resolve_anchors(s)
  if !aok {
    return false
  }
  tpos, tok := engine.read_vec3(s.proc_info.handle, focus + uintptr(s.layout.pos_off))
  if !tok {
    return false
  }
  return cand_reachable(s, world, ppos, tpos)
}

ev_target_hp_below :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  focus, ok := read_focus_ptr(s)
  if !ok || focus == 0 || !focus_obj_live(s, focus) {
    return false
  }
  hp, hok := read_mob_hp(s, focus)
  if !hok {
    return false
  }
  maxv, mok := engine.read_value(s.proc_info.handle, focus + uintptr(s.layout.hp_off + 4), .I32)
  if !mok {
    return false
  }
  maxhp := i64(i32(engine.value_as_u64(.I32, maxv)))
  if maxhp <= 0 {
    return false
  }
  return f64(hp) * 100.0 / f64(maxhp) < ev.nums[0]
}

avail_pet :: proc(session: ^Session) -> (bool, string) {
  if ok, why := avail_attached(session); !ok {
    return false, why
  }
  if session.layout.petid_off == 0 {
    return false, "needs petid_off - summon/unsummon your pet and diff the player object, then 'set petid_off 0x..'"
  }
  return true, ""
}

// Is the loot-collecting pet out? This is the client's own HasActivatedSystemPet() test, which is
// literally `m_dwPetId != NULL_ID`: the field holds the INVENTORY SLOT of the summoned pet item, and
// NULL_ID (0xFFFFFFFF) when nothing is out.
//
// Worth knowing if this ever needs re-deriving: there is no pointer link to follow. The player object
// holds no pointer to the pet, and the pet holds none back - verified by scanning all writable memory
// for both addresses while a pet was out. The association is by slot/OBJID only, so this field (or the
// pet's OBJID at a neighbouring offset) is the only honest signal.
ev_pet_active :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  player := read_ptr_at(s.proc_info.handle, s.proc_info.base + s.layout.player_rva, engine.Value_Type.U32)
  if player == 0 {
    return false
  }
  v, ok := engine.read_value(s.proc_info.handle, player + uintptr(s.layout.petid_off), .U32)
  if !ok {
    return false
  }
  return u32(engine.value_as_u64(.U32, v)) != NULL_ID
}

// Are we standing within <radius> of a world point? The teleport / zone-change confirmation: after a
// hotkey teleport, this is how a script tells "it worked" from "it was on cooldown / I'm still here".
ev_at_position :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  ppos, ok := read_player_pos(ctx.session)
  if !ok {
    return false
  }
  cx, cz, cok := script_event_coord(ctx, ev, 0)
  if !cok {
    return false // a spot we cannot resolve is not a spot we are standing on
  }
  target := [3]f32{cx, ppos[1], cz}
  return engine.dist_horizontal(ppos, target) <= f32(ev.nums[2])
}

// --- where the route has got to -----------------------------------------------------------------
//
// All three read the run's OWN route (Script_Run.route_set, loaded once at rules_begin), not whatever
// set the radar is editing. A behaviour asks about the route it walks; the editing set is a different
// thing that happens to have the same shape.

// The route this run walks, or ok=false when it has none. Nothing here is an error worth tracing: a
// behaviour with no route simply never satisfies a question about one.
@(private = "file")
script_route :: proc(ctx: ^Behaviour_Context) -> (set: Waypoint_Set, ok: bool) {
  run := &ctx.session.script
  if !run.active || len(run.route_set.waypoints) == 0 {
    return {}, false
  }
  return run.route_set, true
}

// Near the stop with that name. Distance is horizontal and the stop's Y is the player's, for the same
// reason a route stores no Y at all (see waypoints.odin).
@(private = "file")
ev_at_stop :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  set, ok := script_route(ctx)
  if !ok {
    return false
  }
  want := strings.trim_space(script_arg(ctx, ev.strs[0]))
  if want == "" {
    return false
  }
  ppos, pok := read_player_pos(ctx.session)
  if !pok {
    return false
  }
  radius := f32(ev.nums[0])
  if radius <= 0 {
    radius = 8
  }
  // EVERY stop with that name, not the first: nothing stops two stops sharing one, and "am I at the
  // Water pocket" should be true at either of them rather than at whichever was placed first.
  for point in set.waypoints {
    if point.name != want {
      continue
    }
    if engine.dist_horizontal(ppos, {point.position[0], ppos[1], point.position[1]}) <= radius {
      return true
    }
  }
  return false
}

// Inside a named section. It reads the CURSOR - the stop being walked to - rather than proximity,
// which is the difference from at_stop: this is true for the whole leg between two stops of the
// section, including the walk in, so a rule gated on it covers the pocket rather than flickering.
@(private = "file")
ev_in_section :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  set, ok := script_route(ctx)
  if !ok {
    return false
  }
  want := strings.trim_space(script_arg(ctx, ev.strs[0]))
  if want == "" {
    return false
  }
  here := ctx.session.script.route_stop
  if here < 0 || here >= len(set.waypoints) {
    return false
  }
  return set.waypoints[here].section == want
}

@(private = "file")
ev_route_done :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return ctx.session.script.active && ctx.session.script.route_done
}

// THE PAINTED LANE, as something a rule can see. A right-drag on the radar publishes a lane into
// session.sweep_path (sweep_arm), and before the rule-list cutover that lane was consumed by a branch
// near the top of auto_tick - so painting one while `auto` ran simply worked. Now the only thing that
// drives a lane is the `sweep_lane` block, which means a lane does nothing unless the behaviour you are
// running places that block. This condition is what closes that: any behaviour can say
// `WHEN a lane is painted DO drive the lane` and paint mode works while it is running.
//
// LEVEL, NOT AN EDGE, for exactly the reasons written out for key_pressed above: the rule's own
// once/while flag turns the level into either meaning. `once` fires one time per stroke (the latch is
// Condition_State.latched, re-armed when the lane is finished or dropped), and `while` stays true for as
// long as there is lane left - which is the form `sweep_lane` wants, because a rule that was cut off one
// tick after arming could never drive anything.
//
// session.sweep_on is the whole answer: sweep_finish clears it when the lane is walked out, sweep_clear
// when it is dropped from the radar or the REPL. No node scan, so this is free on the 20ms tick.
@(private = "file")
ev_lane_painted :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  return ctx.session.sweep_on
}

// --- where the CLIENT is ------------------------------------------------------------------------

// Are we standing in the world, with a character that can be drawn?
//
// THE POINTER IS NOT THE ANSWER, and that is the whole reason this is not a one-liner. g_pPlayer goes
// null on logout and is repopulated early in the load, so a bare null test says "in the world" while the
// loading screen is still up and the object is half-built - and the first thing the behaviour does with
// that answer is walk somewhere. So this asks the same three questions obj_is_selectable asks of a
// target (live vtable, it really is a mover, m_pModel is mapped), which together are what "drawable"
// means here.
//
// WITHOUT ITS HP GATE, deliberately: `currentHP <= 0` means "do not target this corpse" over there and
// would mean "you are not in the world" here. You are; you are dead. A behaviour reacting to that has
// hp_below to do it with.
ev_in_world :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  s := ctx.session
  if !s.attached || s.layout.player_rva == 0 {
    return false
  }
  handle := s.proc_info.handle
  pt := s.ptr_size == 4 ? engine.Value_Type.U32 : engine.Value_Type.U64
  player := read_ptr_at(handle, s.proc_info.base + s.layout.player_rva, pt)
  if player < 0x10000 {
    return false // logged out, or the load has not got this far
  }
  base := s.proc_info.base
  vtable := read_ptr_at(handle, player, pt)
  if vtable < base || vtable >= base + uintptr(s.proc_info.module_size) {
    return false // not a live object yet
  }
  if engine.read_obj_type(handle, player, s.layout.pos_off) != s.layout.mover_type {
    return false
  }
  model := read_ptr_at(handle, player + uintptr(s.layout.model_off), pt)
  if model < 0x10000 {
    return false // allocated but not yet drawable - still the loading screen
  }
  _, mapped := engine.read_value(handle, model, pt)
  return mapped
}

// A map id that cannot be read is NOT a match. During a zone change the world pointer is null or
// half-built, which is exactly when this is being asked - and answering "yes" there would let the next
// step run into a loading screen, the failure the block exists to prevent.
ev_on_map :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  id, ok := waypoint_current_map(ctx.session)
  return ok && f64(id) == ev.nums[0]
}

ev_window_open :: proc(ctx: ^Behaviour_Context, ev: Script_Event, st: ^Event_State) -> bool {
  title := strings.trim_space(script_arg(ctx, ev.strs[0]))
  if title == "" {
    return false // an empty fragment matches every window, which is never what anyone meant
  }
  return wnd_title_on_screen(ctx.session, title, ctx.now)
}

// --- shared helpers used by the tables ---------------------------------------------------------

// Seconds -> nanoseconds, guarding against a negative literal.
script_secs_ns :: proc(secs: f64) -> i64 {
  if secs <= 0 {
    return 0
  }
  return i64(secs * 1e9)
}
