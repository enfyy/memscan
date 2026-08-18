package flyff

import "core:fmt"
import "core:strconv"
import "core:strings"

// ===========================================================================
// THE SETTINGS CATALOG
//
// Every knob that changes how a behaviour farms, in one table, resolved through one pair of procs.
//
// WHY THIS EXISTS. The knobs used to live in three unconnected places and only one of them had a UI:
// a step's own arguments (`kill`'s six params), the document (`route`, `fence`, `ignore_collision`),
// and eleven global keys in flyff.cfg that were reachable ONLY by typing `set` at the REPL - the
// raygui Options panel was never ported to imgui (see gui.odin's header). "Where are all the vars of
// auto?" was a fair question with no good answer.
//
// THE MODEL IS THREE TIERS, narrowest first:
//
//   step arg    "this step differs"        0 / blank = inherit
//   behaviour   "this behaviour differs"   .Inherit  = inherit    (Script_Run.settings)
//   global      your character + defaults  flyff.cfg
//
// Only the first was ever implemented, and it was already spelled this way - see the note above the
// param tables in script_blocks.odin: "every ladder tunable is OPTIONAL with def = 0 meaning use the
// configured value". This generalises that rule to a middle tier rather than inventing a second one.
//
// THE BEHAVIOUR TIER IS NEVER WRITTEN INTO THE GLOBALS. It is parked on the run and consulted at read
// time, which is a deliberate departure from how a behaviour's FENCE works (rules_apply_fence saves
// the live fence, overwrites it, and puts it back at teardown). The fence has to do that because the
// radar and the picker read `session.fence` directly from a dozen places. Settings do not: every read
// comes through here, so there is nothing to overwrite, nothing to restore, and no window in which a
// crash or a missed teardown path leaves the user's own config clobbered. A run that ends any way at
// all - stopped, failed, detached, crashed - cannot leak its tuning into flyff.cfg, because it was
// never in flyff.cfg.
//
// ===========================================================================
// WHICH BLOCKS ARE AFFECTED BY WHICH SETTING, AND WHY THAT CANNOT ROT
// ===========================================================================
//
// The requirement this table was built for: it must always be possible to ask "which behaviour
// actions does this option affect", and the answer must be right at all times. A list maintained by
// hand in the UI would be wrong the first time a block started or stopped reading a knob, and would
// be wrong SILENTLY - the worst kind, because the page would still look authoritative.
//
// So the answer is declared once, on the block, in `Action_Def.reads` / `Event_Def.reads` - the same
// place and the same shape as `can_fail`, which is declared for the same reason (the linter cannot
// ask a proc what it returns). One declaration answers both directions, so the two can never
// disagree with each other:
//
//   which actions does this option affect?  ->  filter ACTIONS/EVENTS by `id in def.reads`
//   which options affect this step?         ->  that step's own `def.reads`
//
// AND THE DECLARATION IS CHECKED, not trusted. `can_fail` is an honour system, and its own comment
// admits a wrong `false` silently turns the warning off. That is not good enough here, so reading a
// setting outside these procs is no longer how it is done: setting_num/setting_on assert that the
// block currently executing declared the id they were handed. An undeclared read fails loudly the
// first time that block runs - under `script selftest`, which runs most of them - instead of quietly
// making the settings page a liar. Asserts compile out in release (-disable-assert), so the check
// costs nothing in the shipped exe; it only has to hold during development, which is when `reads`
// actually changes.
// ===========================================================================

Setting_Id :: enum {
  None,
  Attack_Range,
  Melee_Range,
  Attack_Rate_Ms,
  Density,
  Density_Min_Gain,
  Density_Max_Detour,
  Reach_Gate,
  Stuck_Recovery,
  Preselect,
  Step_Spread,
}

// Which tier OWNS a setting - i.e. the narrowest tier that may state it.
//
// `Global` is not "important", it is "the same on every behaviour by nature". attack_range is your
// character's physical reach: it is calibration, not preference (the Setup dialog has always argued
// this - see the slider's comment in gui.odin), and it is double-duty, feeding both the picker's
// engage range and the sweep brush width. A per-behaviour copy of a physical fact is a per-behaviour
// opportunity to get it wrong.
Setting_Tier :: enum {
  Global,
  Behaviour,
}

Setting_Kind :: enum {
  Num,
  Toggle,
}

// A behaviour-tier toggle. THREE states, because two cannot express "leave it alone": a plain bool
// would make every behaviour that never thought about the reach gate silently declare an opinion
// about it.
//
// `Inherit` is the ZERO VALUE, and that is the whole point of the ordering. A `.bhv` written before
// this existed, a doc built by a proc that does not set the field, and a zero-value Behaviour_Doc
// nothing constructed all mean "as configured" without anyone having to remember to say so. Same
// discipline as Waypoint_Set.once, which is spelled as the exception for exactly this reason.
Setting_Toggle :: enum u8 {
  Inherit,
  On,
  Off,
}

Setting_Def :: struct {
  id:    Setting_Id,
  // The flyff.cfg key and the `set` key, so `settings melee_range` and `set melee_range 4` name the
  // same thing. Behaviour-tier settings reuse it as their `.bhv` line key.
  name:  string,
  // The command that changes YOUR value, when it is not spelled like the key. Every toggle predates
  // this table and got a bare command of its own (`reachgate`, not `reach_gate`), so printing the key
  // as if it were the command hands out advice that does not work. "" means the key IS the command
  // for a toggle, or that it is a numeric key set through `set <name> <value>`.
  cmd:   string,
  title: string,
  help:  string,
  tier:  Setting_Tier,
  kind:  Setting_Kind,
  unit:  string,
  min_value: f64,
  max_value: f64,
}

// The behaviour tier's storage. POD by construction - no strings, no pointers - so it copies by value
// onto Script_Run and into a Behaviour_Doc clone without any ownership to think about, and so
// Flyff_Layout's rule about staying copyable into worker snapshots is never at risk here either.
//
// Numeric fields use 0 = inherit, matching the step-argument convention exactly (`0 uses the
// configured value`, said in every affected param's help text). Toggles use .Inherit as above.
Behaviour_Settings :: struct {
  melee_range:        f32,
  attack_rate_ms:     int,
  density:            Setting_Toggle,
  density_min_gain:   int,
  density_max_detour: f32,
  reach_gate:         Setting_Toggle,
  stuck_recovery:     Setting_Toggle,
  preselect:          Setting_Toggle,
  step_spread:        f32,
}

@(rodata)
SETTINGS := [?]Setting_Def {
  {
    id = .Attack_Range, name = "attack_range", title = "Your reach", tier = .Global, kind = .Num,
    unit = "u", min_value = 0, max_value = 30,
    help = "How close you have to be to hit something, in world units. Melee is roughly 1.5-2. This is " +
    "calibration rather than preference - it is a fact about your character, so it is the same on every " +
    "behaviour and lives in Setup. It is also the sweep brush width, which is why getting it wrong spreads " +
    "targeting in two places at once.",
  },
  {
    id = .Melee_Range, name = "melee_range", title = "On top of me", tier = .Behaviour, kind = .Num,
    unit = "u", min_value = 0, max_value = 30,
    help = "How close a monster has to be to count as already on top of you, in world units. The picker " +
    "takes anything inside this before it considers pack stickiness at all. 3.0 matches what the stuck " +
    "watch treats as 'arrived', so 'close enough to be fighting' means one thing across the tool.",
  },
  {
    id = .Attack_Rate_Ms, name = "attack_rate_ms", title = "Attack cadence", tier = .Behaviour, kind = .Num,
    unit = "ms", min_value = 0, max_value = 2000,
    help = "How fast the attack key is re-pressed, press to press. Pressing attack is also what makes the " +
    "client path to its target, so a slow cadence is a slow walk-in as well as a slow fight. ~100ms matches " +
    "an in-game macro. Floored at the 45ms dwell a press needs to be sampled at all.",
  },
  {
    id = .Density, name = "density", title = "Chase denser packs", tier = .Behaviour, kind = .Toggle,
    help = "Let the picker walk AWAY from a perfectly good monster to reach a better pack. Off by default, " +
    "and opt-in on purpose: it reads as the bot jumping around unless you asked for it. The two gates below " +
    "only do anything while this is on.",
  },
  {
    id = .Density_Min_Gain, name = "density_min_gain", title = "Worth leaving for", tier = .Behaviour, kind = .Num,
    unit = "mobs", min_value = 0, max_value = 50,
    help = "How many EXTRA monsters a denser pack must be worth before the picker abandons this one for it. " +
    "Does nothing while 'chase denser packs' is off.",
  },
  {
    id = .Density_Max_Detour, name = "density_max_detour", title = "Furthest detour", tier = .Behaviour, kind = .Num,
    unit = "u", min_value = 0, max_value = 200,
    help = "How far you are willing to walk for that denser pack, in world units. Does nothing while 'chase " +
    "denser packs' is off.",
  },
  {
    id = .Reach_Gate, name = "reach_gate", cmd = "reachgate", title = "Check the path is clear", tier = .Behaviour, kind = .Toggle,
    help = "Skip monsters the collision oracle says you cannot walk to, instead of taking them and relying on " +
    "the stuck watch to notice. Turn it OFF for a map whose floor props do not really block - most dungeons - " +
    "where the gate excludes most of the room and the picker starves. Everywhere else, off will happily walk " +
    "you into a wall. (This is the setting the .bhv file calls 'ignore_collision'.)",
  },
  {
    id = .Stuck_Recovery, name = "stuck", title = "Give up when stuck", tier = .Behaviour, kind = .Toggle,
    help = "The distance-plateau watch that drops a monster you have stopped closing on. Off holds the target " +
    "no matter what, which is what ranged play wants.",
  },
  {
    id = .Preselect, name = "preselect", title = "Scan during the fight", tier = .Behaviour, kind = .Toggle,
    help = "Enumerate the next batch of candidates while the current fight is still going, so the pick after a " +
    "kill is instant instead of waiting on a full process scan. Free (it runs on a worker with no lock held) " +
    "and worth 100-200ms a kill. Off is for diagnosing.",
  },
  {
    id = .Step_Spread, name = "la_step_spread", title = "Approach wander", tier = .Behaviour, kind = .Num,
    unit = "u", min_value = 0, max_value = 50,
    help = "How far to the side an approach hop may wander from the straight line, in world units. Walking a " +
    "dead-straight line at a monster is the most obviously non-human thing the tool does.",
  },
}

setting_def :: proc(id: Setting_Id) -> ^Setting_Def {
  for &s in SETTINGS {
    if s.id == id {
      return &s
    }
  }
  return nil
}

setting_by_name :: proc(name: string) -> ^Setting_Def {
  for &s in SETTINGS {
    if strings.equal_fold(s.name, name) {
      return &s
    }
  }
  return nil
}

// ===========================================================================
// The declaration check
// ===========================================================================

// Which blocks name <id> in their `reads`. Allocated on the temp allocator - this is a UI/CLI helper,
// never a hot path.
setting_readers :: proc(id: Setting_Id, allocator := context.temp_allocator) -> []string {
  out := make([dynamic]string, allocator)
  for &a in ACTIONS {
    if id in a.reads {
      append(&out, a.name)
    }
  }
  for &e in EVENTS {
    if id in e.reads {
      append(&out, e.name)
    }
  }
  return out[:]
}

// Does the block currently executing declare that it reads <id>?
//
// Nothing executing is fine and returns true: the CLI and the settings page resolve values outside
// any block, and they are readers of the table rather than consumers of a tier.
@(private = "file")
setting_declared :: proc(ctx: ^Behaviour_Context, id: Setting_Id) -> bool {
  if ctx == nil {
    return true
  }
  if ctx.executing_action != .None {
    def := action_def(ctx.executing_action)
    return def == nil || id in def.reads
  }
  if ctx.executing_event != .None {
    def := event_def(ctx.executing_event)
    return def == nil || id in def.reads
  }
  return true
}

// The assert's message, built only when it is about to fire.
@(private = "file")
setting_undeclared_why :: proc(ctx: ^Behaviour_Context, id: Setting_Id) -> string {
  who := "?"
  if ctx != nil && ctx.executing_action != .None {
    if def := action_def(ctx.executing_action); def != nil {
      who = def.name
    }
  } else if ctx != nil && ctx.executing_event != .None {
    if def := event_def(ctx.executing_event); def != nil {
      who = def.name
    }
  }
  name := "?"
  if def := setting_def(id); def != nil {
    name = def.name
  }
  return fmt.tprintf(
    "block '%s' read the setting '%s' without declaring it. Add .%v to its `reads` in the block catalog - " +
    "the settings page derives 'which actions does this option affect' from that field, and an undeclared " +
    "read makes it silently wrong.",
    who,
    name,
    id,
  )
}

// ===========================================================================
// The resolvers - the ONLY way to read a setting
// ===========================================================================

// step arg -> behaviour -> global, for a numeric setting. <step_arg> is the block's own argument,
// where 0 means "inherit" exactly as every affected param's help text already promises.
setting_num :: proc(ctx: ^Behaviour_Context, id: Setting_Id, step_arg: f64 = 0) -> f64 {
  assert(setting_declared(ctx, id), setting_undeclared_why(ctx, id))
  if step_arg > 0 {
    return step_arg
  }
  return setting_num_session(ctx == nil ? nil : ctx.session, id)
}

// step arg -> behaviour -> global, for a toggle.
setting_on :: proc(ctx: ^Behaviour_Context, id: Setting_Id) -> bool {
  assert(setting_declared(ctx, id), setting_undeclared_why(ctx, id))
  return setting_on_session(ctx == nil ? nil : ctx.session, id)
}

// The session-level twin, for the picker ladder.
//
// The ladder (target.odin) is not a block - it runs under `auto` and inside whichever block asked for
// a pick - so there is no `reads` to check against and no step argument to prefer. The blocks that
// INVOKE it declare its settings instead, which keeps the settings page's answer phrased as "these
// actions", which is the answer a person wants: nobody is looking for "the rung 5 candidate scorer".
setting_num_session :: proc(session: ^Session, id: Setting_Id) -> f64 {
  if session == nil {
    return setting_default(id)
  }
  behaviour := session.script.active ? &session.script.settings : nil
  L := &session.layout
  switch id {
  case .Attack_Range:
    return f64(L.attack_range) // Global tier: no behaviour override by design.
  case .Melee_Range:
    if behaviour != nil && behaviour.melee_range > 0 {
      return f64(behaviour.melee_range)
    }
    return f64(L.melee_range)
  case .Attack_Rate_Ms:
    if behaviour != nil && behaviour.attack_rate_ms > 0 {
      return f64(behaviour.attack_rate_ms)
    }
    return f64(L.attack_rate_ms)
  case .Density_Min_Gain:
    if behaviour != nil && behaviour.density_min_gain > 0 {
      return f64(behaviour.density_min_gain)
    }
    return f64(L.density_min_gain)
  case .Density_Max_Detour:
    if behaviour != nil && behaviour.density_max_detour > 0 {
      return f64(behaviour.density_max_detour)
    }
    return f64(L.density_max_detour)
  case .Step_Spread:
    if behaviour != nil && behaviour.step_spread > 0 {
      return f64(behaviour.step_spread)
    }
    return f64(L.la_step_spread)
  case .Density, .Reach_Gate, .Stuck_Recovery, .Preselect:
    return setting_on_session(session, id) ? 1 : 0
  case .None:
  }
  return 0
}

setting_on_session :: proc(session: ^Session, id: Setting_Id) -> bool {
  if session == nil {
    return setting_default(id) != 0
  }
  behaviour := session.script.active ? &session.script.settings : nil
  resolve :: proc(override: Setting_Toggle, global: bool) -> bool {
    switch override {
    case .On:
      return true
    case .Off:
      return false
    case .Inherit:
    }
    return global
  }
  switch id {
  case .Density:
    return resolve(behaviour == nil ? .Inherit : behaviour.density, session.layout.density_on)
  case .Reach_Gate:
    return resolve(behaviour == nil ? .Inherit : behaviour.reach_gate, session.reach_gate_on)
  case .Stuck_Recovery:
    return resolve(behaviour == nil ? .Inherit : behaviour.stuck_recovery, session.auto_stuck_on)
  case .Preselect:
    return resolve(behaviour == nil ? .Inherit : behaviour.preselect, session.preselect_on)
  case .Attack_Range, .Melee_Range, .Attack_Rate_Ms, .Density_Min_Gain, .Density_Max_Detour, .Step_Spread:
    return setting_num_session(session, id) != 0
  case .None:
  }
  return false
}

// The compiled-in default, for a detached session (no flyff.cfg has been read, so the layout is the
// built-in defaults anyway) and for the selftest.
setting_default :: proc(id: Setting_Id) -> f64 {
  switch id {
  case .Attack_Range:
    return f64(f32(FLYFF_ATTACK_RANGE))
  case .Melee_Range:
    return f64(FLYFF_MELEE_RANGE)
  case .Attack_Rate_Ms:
    return f64(FLYFF_ATTACK_RATE_MS)
  case .Density:
    return FLYFF_DENSITY_ON ? 1 : 0
  case .Density_Min_Gain:
    return f64(FLYFF_DENSITY_MIN_GAIN)
  case .Density_Max_Detour:
    return f64(FLYFF_DENSITY_MAX_DETOUR)
  case .Reach_Gate:
    return FLYFF_REACH_GATE_ON ? 1 : 0
  case .Stuck_Recovery:
    return FLYFF_STUCK_ON ? 1 : 0
  case .Preselect:
    return FLYFF_PRESELECT_ON ? 1 : 0
  case .Step_Spread:
    return f64(FLYFF_LA_STEP_SPREAD)
  case .None:
  }
  return 0
}

// ===========================================================================
// The behaviour tier, as text
// ===========================================================================

// Is anything overridden at all? Drives both "write no lines" on save and "(nothing overridden)" in
// the listing.
behaviour_settings_any :: proc(s: Behaviour_Settings) -> bool {
  return s != Behaviour_Settings{}
}

// How many knobs this behaviour states, EXCLUDING the reach gate - that one already has a chip and a
// checkbox of its own, and counting it twice would read as two separate facts.
behaviour_settings_tuned_count :: proc(s: Behaviour_Settings) -> int {
  n := 0
  for &def in SETTINGS {
    if def.tier != .Behaviour || def.id == .Reach_Gate {
      continue
    }
    if behaviour_setting_text(s, def.id) != "" {
      n += 1
    }
  }
  return n
}

// Read one behaviour-tier override as a display string, or "" when it inherits.
behaviour_setting_text :: proc(s: Behaviour_Settings, id: Setting_Id) -> string {
  toggle :: proc(t: Setting_Toggle) -> string {
    switch t {
    case .On:
      return "on"
    case .Off:
      return "off"
    case .Inherit:
    }
    return ""
  }
  num :: proc(v: f64) -> string {
    return setting_num_text(v)
  }
  switch id {
  // The float cases go through num, which drops a trailing ".0" - this string is what the .bhv WRITER
  // emits, so "melee_range 4" has to come back out as `4` and not as `4.000000`. The selftest's
  // round-trip is what holds that: it sets from a string and compares this back to it.
  case .Melee_Range:
    return s.melee_range > 0 ? num(f64(s.melee_range)) : ""
  case .Attack_Rate_Ms:
    return s.attack_rate_ms > 0 ? fmt.tprintf("%d", s.attack_rate_ms) : ""
  case .Density_Min_Gain:
    return s.density_min_gain > 0 ? fmt.tprintf("%d", s.density_min_gain) : ""
  case .Density_Max_Detour:
    return s.density_max_detour > 0 ? num(f64(s.density_max_detour)) : ""
  case .Step_Spread:
    return s.step_spread > 0 ? num(f64(s.step_spread)) : ""
  case .Density:
    return toggle(s.density)
  case .Reach_Gate:
    return toggle(s.reach_gate)
  case .Stuck_Recovery:
    return toggle(s.stuck_recovery)
  case .Preselect:
    return toggle(s.preselect)
  case .Attack_Range, .None:
    // Global tier - a behaviour cannot state it, so it never has an override to show.
  }
  return ""
}

// Write one behaviour-tier override from text. Returns false with a reason the caller can print.
// Shared by the `.bhv` parser and the `settings` command so a file and a typed command cannot
// disagree about what "off" means.
behaviour_setting_set :: proc(s: ^Behaviour_Settings, id: Setting_Id, value: string) -> (ok: bool, why: string) {
  def := setting_def(id)
  if def == nil {
    return false, "unknown setting"
  }
  if def.tier == .Global {
    return false, fmt.tprintf(
      "'%s' is the same on every behaviour (it is a fact about your character, not about this behaviour) - set it with 'set %s <value>'",
      def.name,
      def.name,
    )
  }
  if def.kind == .Toggle {
    t: Setting_Toggle
    switch {
    case value == "" || strings.equal_fold(value, "inherit") || strings.equal_fold(value, "-"):
      t = .Inherit
    case strings.equal_fold(value, "on") || value == "1" || strings.equal_fold(value, "true"):
      t = .On
    case strings.equal_fold(value, "off") || value == "0" || strings.equal_fold(value, "false"):
      t = .Off
    case:
      return false, fmt.tprintf("'%s' wants on, off or inherit - got '%s'", def.name, value)
    }
    switch id {
    case .Density:
      s.density = t
    case .Reach_Gate:
      s.reach_gate = t
    case .Stuck_Recovery:
      s.stuck_recovery = t
    case .Preselect:
      s.preselect = t
    case .Attack_Range, .Melee_Range, .Attack_Rate_Ms, .Density_Min_Gain, .Density_Max_Detour, .Step_Spread, .None:
    }
    return true, ""
  }

  if value == "" || strings.equal_fold(value, "inherit") || value == "-" {
    return behaviour_setting_clear(s, id), ""
  }
  v, parsed := strconv.parse_f64(value)
  if !parsed || v < 0 {
    return false, fmt.tprintf("'%s' wants a number >= 0 (0 means 'as configured') - got '%s'", def.name, value)
  }
  if def.max_value > 0 && v > def.max_value {
    return false, fmt.tprintf("'%s' tops out at %v%s - got %v", def.name, def.max_value, def.unit, v)
  }
  switch id {
  case .Melee_Range:
    s.melee_range = f32(v)
  case .Attack_Rate_Ms:
    s.attack_rate_ms = int(v)
  case .Density_Min_Gain:
    s.density_min_gain = int(v)
  case .Density_Max_Detour:
    s.density_max_detour = f32(v)
  case .Step_Spread:
    s.step_spread = f32(v)
  case .Attack_Range, .Density, .Reach_Gate, .Stuck_Recovery, .Preselect, .None:
  }
  return true, ""
}

// The trailing note `status` appends to a global toggle's line when the RUNNING behaviour overrules
// it, so a status that says "reach-gate ON" can never look like the last word while something states
// otherwise. "" whenever nothing is running or nothing is overridden.
status_override_note :: proc(session: ^Session, id: Setting_Id) -> string {
  if session == nil || !session.script.active {
    return ""
  }
  stated := behaviour_setting_text(session.script.settings, id)
  if stated == "" {
    return ""
  }
  def := setting_def(id)
  unit := def == nil ? "" : def.unit
  return fmt.tprintf("  (the running behaviour states %s%s, which wins while it runs)", stated, unit)
}

// ===========================================================================
// `settings` - the CLI surface
// ===========================================================================

// settings                -> every option, its effective value, and which tier won
// settings <name>         -> one option in full, with the blocks it affects
// settings <name> <value> -> state it on the OPEN behaviour (see cli_settings' note on which one)
//
// This exists because the settings page is a window, and the window is the half that cannot be
// verified without a human looking at it. Everything the page can say, this says too.
cli_settings :: proc(session: ^Session, args: []string) {
  if len(args) >= 1 {
    def := setting_by_name(args[0])
    if def == nil {
      fmt.eprintfln("unknown setting '%s'. 'settings' with no arguments lists them all.", args[0])
      return
    }
    settings_print_one(session, def)
    return
  }
  settings_print_all(session)
}

@(private = "file")
settings_print_all :: proc(session: ^Session) {
  running := session.script.active
  fmt.println("SETTINGS - what a behaviour farms like. Narrowest tier wins:")
  fmt.println("  a step's own argument  >  the behaviour  >  your configuration")
  fmt.println("")
  if running {
    fmt.printfln("running: '%s'%s", session.script.name, behaviour_settings_any(session.script.settings) ? "" : "  (states none of its own)")
  } else {
    fmt.println("nothing running - every value below is your own configuration.")
  }
  fmt.println("")
  fmt.printfln("  %-20s %-12s %-10s %s", "OPTION", "EFFECTIVE", "FROM", "AFFECTS")
  for &s in SETTINGS {
    effective := settings_effective_text(session, s.id)
    from := "you"
    if s.tier == .Global {
      from = "you"
    } else if running && behaviour_setting_text(session.script.settings, s.id) != "" {
      from = "behaviour"
    }
    readers := setting_readers(s.id)
    affects := len(readers) == 0 ? "(nothing yet)" : strings.join(readers, ", ", context.temp_allocator)
    fmt.printfln("  %-20s %-12s %-10s %s", s.name, effective, from, affects)
  }
  fmt.println("")
  fmt.println("'settings <name>' for what one of them means and exactly which blocks read it.")
}

@(private = "file")
settings_print_one :: proc(session: ^Session, def: ^Setting_Def) {
  fmt.printfln("%s  -  %s", def.name, def.title)
  fmt.println("")
  fmt.printfln("  %s", def.help)
  fmt.println("")
  fmt.printfln("  effective now : %s", settings_effective_text(session, def.id))
  switch def.tier {
  case .Global:
    fmt.printfln("  tier          : yours, on every behaviour ('set %s <value>')", def.name)
  case .Behaviour:
    stated := session.script.active ? behaviour_setting_text(session.script.settings, def.id) : ""
    if stated != "" {
      fmt.printfln("  tier          : stated by the running behaviour '%s' as %s, which wins", session.script.name, stated)
    } else {
      fmt.printfln("  tier          : a behaviour may state its own; none is right now, so yours applies")
    }
    if def.kind == .Toggle {
      fmt.printfln(
        "  yours         : %s ('%s on|off')",
        setting_num_session_global(session, def.id) != 0 ? "on" : "off",
        def.cmd != "" ? def.cmd : def.name,
      )
    } else {
      fmt.printfln("  yours         : %s ('set %s <value>')", setting_value_text(setting_num_session_global(session, def.id), def), def.name)
    }
  }
  fmt.println("")
  readers := setting_readers(def.id)
  if len(readers) == 0 {
    fmt.println("  AFFECTS       : nothing yet - no block declares that it reads this.")
  } else {
    fmt.printfln("  AFFECTS       : %s", strings.join(readers, ", ", context.temp_allocator))
    fmt.println("                  (derived from the block catalog, so it cannot go out of date)")
  }
}

// The global tier alone, ignoring any running behaviour - "what is YOURS", for the listing.
@(private = "file")
setting_num_session_global :: proc(session: ^Session, id: Setting_Id) -> f64 {
  if session == nil {
    return setting_default(id)
  }
  L := &session.layout
  #partial switch id {
  case .Attack_Range:
    return f64(L.attack_range)
  case .Melee_Range:
    return f64(L.melee_range)
  case .Attack_Rate_Ms:
    return f64(L.attack_rate_ms)
  case .Density_Min_Gain:
    return f64(L.density_min_gain)
  case .Density_Max_Detour:
    return f64(L.density_max_detour)
  case .Step_Spread:
    return f64(L.la_step_spread)
  case .Density:
    return L.density_on ? 1 : 0
  case .Reach_Gate:
    return session.reach_gate_on ? 1 : 0
  case .Stuck_Recovery:
    return session.auto_stuck_on ? 1 : 0
  case .Preselect:
    return session.preselect_on ? 1 : 0
  }
  return 0
}

// Your configured value for every setting, for the frame snapshot the draw phase reads. Deliberately
// the GLOBAL tier only: the page draws what a behaviour would fall back to, and mixing the running
// behaviour's overrides in here would make the editor's "as configured" hint change depending on what
// happened to be farming at the time.
settings_snapshot_yours :: proc(session: ^Session) -> (out: [Setting_Id]f64) {
  for id in Setting_Id {
    if id == .None {
      continue
    }
    out[id] = setting_num_session_global(session, id)
  }
  return
}

// A behaviour-tier toggle's raw state, for a UI that has to distinguish all three.
behaviour_setting_toggle :: proc(s: Behaviour_Settings, id: Setting_Id) -> Setting_Toggle {
  #partial switch id {
  case .Density:
    return s.density
  case .Reach_Gate:
    return s.reach_gate
  case .Stuck_Recovery:
    return s.stuck_recovery
  case .Preselect:
    return s.preselect
  }
  return .Inherit
}

settings_effective_text :: proc(session: ^Session, id: Setting_Id) -> string {
  def := setting_def(id)
  if def == nil {
    return "?"
  }
  if def.kind == .Toggle {
    return setting_on_session(session, id) ? "on" : "off"
  }
  return setting_value_text(setting_num_session(session, id), def)
}

// A number with its unit, for a human.
//
// TWO DECIMALS AT MOST, and none when it is a whole number. Every one of these is an f32 widened to
// f64 on the way through the resolver, and `%v` on the result prints the widening artifact - an
// attack_range of 16.16 reads back as "16.15999984741211u", which looks like the tool has lost the
// value rather than like a float being a float.
setting_value_text :: proc(value: f64, def: ^Setting_Def) -> string {
  unit := def == nil || def.unit == "" ? "" : fmt.tprintf(" %s", def.unit)
  return fmt.tprintf("%s%s", setting_num_text(value), unit)
}

// A float as short as it can honestly be: no decimal point on a whole number, and no trailing zeros on
// anything else.
//
// The trailing-zero trim is not cosmetic - this is the text the .bhv WRITER emits, so `%.2f` alone
// would turn a file's `set melee_range 4.5` into `set melee_range 4.50` on its next save. Harmless to
// re-read, but it means the round-trip is not a fixed point, and the selftest that compares set-then-
// read-back is what caught it.
setting_num_text :: proc(value: f64) -> string {
  if value == f64(int(value)) {
    return fmt.tprintf("%d", int(value))
  }
  s := fmt.tprintf("%.2f", value)
  for len(s) > 0 && s[len(s) - 1] == '0' {
    s = s[:len(s) - 1]
  }
  if len(s) > 0 && s[len(s) - 1] == '.' {
    s = s[:len(s) - 1]
  }
  return s
}

// ===========================================================================
// Self-test
// ===========================================================================

// What this has to prove, and what it deliberately cannot.
//
// CAN: the catalog is complete and internally consistent, the tier ladder resolves in the right order,
// every knob's text form survives a round-trip, and the declaration check actually FIRES - that last
// one is the whole anti-drift mechanism, and a guard nobody has watched fail is a guard you do not
// have. It is proved by feeding a context that names a block which does not declare the setting and
// confirming setting_declared says so, the same way ladder_avoid_selftest proves itself by putting the
// bug back.
//
// CANNOT: that a block's `reads` is COMPLETE. Nothing here can know that `kill` consults the attack
// cadence - only running it can, which is what the runtime assert is for. What this can catch is the
// cheaper half of the same mistake: a setting no block reads at all, which means the page would list
// it and say it affects nothing.
settings_selftest :: proc() {
  fmt.println("=== settings ===")
  fails := 0

  fmt.println("  --- the catalog ---")
  for id in Setting_Id {
    if id == .None {
      continue
    }
    def := setting_def(id)
    if def == nil {
      fmt.eprintfln("  FAIL: %v has no row in SETTINGS - it would resolve to 0 and show as '?'", id)
      fails += 1
      continue
    }
    if def.name == "" || def.title == "" || def.help == "" {
      fmt.eprintfln("  FAIL: %v is missing a name, title or help - the page has nothing to draw", id)
      fails += 1
    }
    if setting_by_name(def.name) != def {
      fmt.eprintfln("  FAIL: '%s' does not resolve back to itself by name - a duplicate key?", def.name)
      fails += 1
    }
    // The one thing the page's "affects" row cannot survive: an option nothing reads. It is not
    // necessarily a bug in the block catalog - it can equally be a setting that outlived its consumer -
    // but either way the page would print a promise it cannot keep.
    if len(setting_readers(id)) == 0 {
      fmt.eprintfln("  FAIL: no block declares that it reads '%s', so the page would say it affects nothing", def.name)
      fails += 1
    }
  }
  // And the reverse: a `reads` bit that names nothing real.
  for &a in ACTIONS {
    if .None in a.reads {
      fmt.eprintfln("  FAIL: block '%s' declares .None in its reads", a.name)
      fails += 1
    }
  }
  for &e in EVENTS {
    if .None in e.reads {
      fmt.eprintfln("  FAIL: condition '%s' declares .None in its reads", e.name)
      fails += 1
    }
  }

  fmt.println("  --- the tier ladder ---")
  // A session with a known global tier and a behaviour that overrides half of it. `script.active` is
  // what arms the behaviour tier at all, so it is set directly here - this is the resolver under test,
  // not the run loop.
  session := Session{}
  session.layout = flyff_layout_default()
  session.layout.melee_range = 3
  session.layout.attack_rate_ms = 100
  session.reach_gate_on = true
  session.preselect_on = true
  session.auto_stuck_on = true
  session.layout.density_on = false

  // Nothing running: every resolve is the global tier.
  if got := setting_num_session(&session, .Melee_Range); got != 3 {
    fmt.eprintfln("  FAIL: with nothing running melee_range should be yours (3) - got %v", got)
    fails += 1
  }
  if !setting_on_session(&session, .Reach_Gate) {
    fmt.eprintln("  FAIL: with nothing running the reach gate should be yours (on)")
    fails += 1
  }

  // A behaviour that states its own. THE LOAD-BEARING CASE is the toggle it turns OFF while the global
  // is ON: an implementation that treated .Off as "unset" would silently return the global and every
  // dungeon behaviour would get its reach gate back.
  session.script.active = true
  session.script.settings = Behaviour_Settings {
    melee_range = 7,
    reach_gate  = .Off,
    density     = .On,
  }
  if got := setting_num_session(&session, .Melee_Range); got != 7 {
    fmt.eprintfln("  FAIL: the behaviour states melee_range 7 and should win - got %v", got)
    fails += 1
  }
  if setting_on_session(&session, .Reach_Gate) {
    fmt.eprintln("  FAIL: the behaviour states reach_gate off and should win over your 'on'")
    fails += 1
  }
  if !setting_on_session(&session, .Density) {
    fmt.eprintln("  FAIL: the behaviour states density on and should win over your 'off'")
    fails += 1
  }
  // ...and what it did NOT state still falls through to you, in both directions.
  if got := setting_num_session(&session, .Attack_Rate_Ms); got != 100 {
    fmt.eprintfln("  FAIL: attack_rate_ms was not stated, so it should still be yours (100) - got %v", got)
    fails += 1
  }
  if !setting_on_session(&session, .Preselect) {
    fmt.eprintln("  FAIL: preselect was not stated, so it should still be yours (on)")
    fails += 1
  }
  // The step tier beats both. Passing 0 means "inherit", which is the convention every affected
  // param's help text already promises - so 0 must NOT read as "zero".
  ctx := Behaviour_Context{session = &session}
  if got := setting_num(&ctx, .Melee_Range, 12); got != 12 {
    fmt.eprintfln("  FAIL: a step argument should beat the behaviour - got %v", got)
    fails += 1
  }
  if got := setting_num(&ctx, .Melee_Range, 0); got != 7 {
    fmt.eprintfln("  FAIL: a step argument of 0 means inherit, so the behaviour's 7 should win - got %v", got)
    fails += 1
  }
  // attack_range is global by design: a behaviour cannot state it, and refusing to is part of the model
  // rather than a missing case.
  probe := Behaviour_Settings{}
  if ok, _ := behaviour_setting_set(&probe, .Attack_Range, "5"); ok {
    fmt.eprintln("  FAIL: a behaviour was allowed to state attack_range, which is global by design")
    fails += 1
  }
  session.script.active = false

  fmt.println("  --- the declaration check ---")
  // NON-VACUOUS: `wait` declares no settings, so naming it must make the check fail. If this ever
  // starts passing, the assert behind it has stopped protecting anything.
  guard := Behaviour_Context{session = &session}
  guard.executing_action = .Wait
  if setting_declared_for_test(&guard, .Attack_Rate_Ms) {
    fmt.eprintln("  FAIL: the declaration check passed a block that does not declare the setting - the runtime assert is inert")
    fails += 1
  }
  // ...and `kill`, which does declare it, must pass. A check that refuses everything is equally useless.
  guard.executing_action = .Kill
  if !setting_declared_for_test(&guard, .Attack_Rate_Ms) {
    fmt.eprintln("  FAIL: the declaration check refused 'kill', which declares attack_rate_ms")
    fails += 1
  }
  // Outside any block nothing is checked - the CLI and the page resolve values with no block running.
  guard.executing_action = .None
  if !setting_declared_for_test(&guard, .Attack_Rate_Ms) {
    fmt.eprintln("  FAIL: a read outside any block should not be checked against anything")
    fails += 1
  }

  fmt.println("  --- text round-trip ---")
  // Every behaviour-tier knob, through the same pair the .bhv writer and reader use. "off" is in here
  // for each toggle because it is the value most easily lost: it is falsey, and any code that tests the
  // value rather than the STATE drops it and silently inherits instead.
  cases := [?]struct {
    id:    Setting_Id,
    value: string,
  } {
    {.Melee_Range, "4.5"},
    {.Attack_Rate_Ms, "250"},
    {.Density_Min_Gain, "5"},
    {.Density_Max_Detour, "35"},
    {.Step_Spread, "12"},
    {.Density, "on"},
    {.Density, "off"},
    {.Reach_Gate, "on"},
    {.Reach_Gate, "off"},
    {.Stuck_Recovery, "off"},
    {.Preselect, "off"},
  }
  for c in cases {
    s := Behaviour_Settings{}
    if ok, why := behaviour_setting_set(&s, c.id, c.value); !ok {
      fmt.eprintfln("  FAIL: could not set %v to '%s' - %s", c.id, c.value, why)
      fails += 1
      continue
    }
    if got := behaviour_setting_text(s, c.id); got != c.value {
      fmt.eprintfln("  FAIL: %v set to '%s' reads back as '%s'", c.id, c.value, got)
      fails += 1
      continue
    }
    if !behaviour_settings_any(s) {
      fmt.eprintfln("  FAIL: %v = '%s' is an override but the doc reports none", c.id, c.value)
      fails += 1
    }
    // Clearing has to return it to inheriting, or an editor could never take an override back off.
    behaviour_setting_clear(&s, c.id)
    if got := behaviour_setting_text(s, c.id); got != "" {
      fmt.eprintfln("  FAIL: %v did not clear - still reads '%s'", c.id, got)
      fails += 1
    }
    if behaviour_settings_any(s) {
      fmt.eprintfln("  FAIL: %v cleared but the doc still reports an override", c.id)
      fails += 1
    }
  }
  // A rejected value must leave the struct alone rather than half-written.
  bad := Behaviour_Settings{melee_range = 4}
  if ok, _ := behaviour_setting_set(&bad, .Melee_Range, "banana"); ok || bad.melee_range != 4 {
    fmt.eprintln("  FAIL: a value that does not parse was accepted, or clobbered the old one")
    fails += 1
  }

  if fails == 0 {
    fmt.println(
      "  PASS: the catalog is complete and every option has a reader, the step > behaviour > yours ladder " +
      "resolves in that order (0 and 'off' both survive), attack_range stays global, the declaration check " +
      "fires on an undeclared read and only then, and every knob round-trips through text",
    )
  } else {
    fmt.eprintfln("  %d FAILURE(S)", fails)
  }
}

// setting_declared is file-private so nothing outside can route around the check by asking politely.
// The self-test is the one caller that needs to OBSERVE it rather than trip it, since tripping it is an
// assert and an assert ends the process rather than failing a section.
setting_declared_for_test :: proc(ctx: ^Behaviour_Context, id: Setting_Id) -> bool {
  return setting_declared(ctx, id)
}

behaviour_setting_clear :: proc(s: ^Behaviour_Settings, id: Setting_Id) -> bool {
  switch id {
  case .Melee_Range:
    s.melee_range = 0
  case .Attack_Rate_Ms:
    s.attack_rate_ms = 0
  case .Density_Min_Gain:
    s.density_min_gain = 0
  case .Density_Max_Detour:
    s.density_max_detour = 0
  case .Step_Spread:
    s.step_spread = 0
  case .Density:
    s.density = .Inherit
  case .Reach_Gate:
    s.reach_gate = .Inherit
  case .Stuck_Recovery:
    s.stuck_recovery = .Inherit
  case .Preselect:
    s.preselect = .Inherit
  case .Attack_Range, .None:
    return false
  }
  return true
}
