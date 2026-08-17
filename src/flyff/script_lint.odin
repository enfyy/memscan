package flyff

import "core:fmt"
import "core:slice"
import "core:strings"

// ===========================================================================
// Behaviour lint - everything that is wrong with a behaviour BEFORE you run it.
//
// WHY THIS EXISTS. The editor could save a behaviour that loaded fine and then failed on its second
// step with the reason on a console nobody was looking at. Every mistake below is one the editor
// renders as a perfectly finished-looking row:
//
//   `var @dir D`             creates a variable literally called "@dir", which no @name can reference
//   `key_down @dir`          with nothing in the behaviour setting `dir`
//   `key_down Q7`            a key name that is not a key name
//   an `always` rule with rules under it, which can therefore never run
//
// IT GOT MUCH SHORTER WITH THE GRAPH. Most of what a chart linter did was answer "can control actually
// get here" - reachability, dangling edges, unwired arms, "does a wait come before this node on every
// path into it". A list has no edges, so the answer is always yes unless something above it is
// unconditional, and that is one check rather than four walks.
//
// ONE ANALYZER, THREE CONSUMERS. The editor's Problems tab, the save button, and `script lint <name>`
// all read this - the same reason the block catalog is one table. A check that only the CLI ran would be
// a check the person authoring in the editor never sees, which is the exact failure being fixed.
//
// NO SESSION, ON PURPOSE. This runs on the GUI thread, which may not touch Session unlocked, so every
// check here is answerable from the DOCUMENT alone. That is why the unset-variable check says "nothing
// in this behaviour sets it" rather than "it is not set": whether the REPL happens to have one right
// now is a different question, and a linter that changed its mind based on live state would be
// untrustworthy. Availability (`script_check_avail`, which does need a session) stays on the run gate.
// ===========================================================================

Chart_Problem_Level :: enum {
  Error,   // it will not do what the chart says: a dead edge, an argument that cannot work
  Warning, // it will probably not do what you meant
  Note,    // worth knowing, and legitimate
}

CHART_PROBLEM_LEVEL_NAMES := [Chart_Problem_Level]string {
  .Error   = "ERROR",
  .Warning = "warning",
  .Note    = "note",
}

Chart_Problem :: struct {
  node:  Node_Id, // 0 = about the document as a whole
  level: Chart_Problem_Level,
  text:  string, // what is wrong
  hint:  string, // what to do about it
  // Is this about the DOCUMENT, or about this machine? The header above says every check here is
  // answerable from the document alone, and one of them is not: whether a named interaction has been
  // recorded is a question about the interactions/ directory. That is still worth saying to the person
  // authoring - it is how a typo in a name gets caught - but it is not a defect in the behaviour, so
  // anything asserting that a SHIPPED behaviour lints clean has to be able to tell the two apart.
  // Without this, seeding a behaviour that drives a recording nobody has made yet turns the selftest
  // permanently red on every fresh checkout, and a suite that is always red is a suite nobody reads.
  environmental: bool,
}

// Everything wrong with <doc>, worst first. Strings are allocated from <allocator> (temp by default), so
// a caller that keeps the list past the frame has to say so.
//
// Sorted by LEVEL only, keeping document order within a level: the order nodes were authored in is the
// order the author will look for them, and a secondary sort on node id would scatter one section's
// problems through the list.
script_lint :: proc(doc: ^Behaviour_Doc, allocator := context.temp_allocator) -> []Chart_Problem {
  context.allocator = allocator
  out := make([dynamic]Chart_Problem, allocator)
  lint_rules(doc, &out)
  return out[:]
}

// How many of <problems> are at <level>. The toolbar badge and the tab headers want a count, and
// counting at the call site three times is how the three would disagree.
script_lint_count :: proc(problems: []Chart_Problem, level: Chart_Problem_Level) -> int {
  n := 0
  for p in problems {
    if p.level == level {
      n += 1
    }
  }
  return n
}

// --- the rule list ---------------------------------------------------------------------------------

// Everything a rule list can get wrong.
@(private = "file")
lint_rules :: proc(doc: ^Behaviour_Doc, out: ^[dynamic]Chart_Problem) {
  set_names := lint_variables_set(doc)
  defer delete(set_names)

  for level in Chart_Problem_Level {
    if level == .Error {
      if len(doc.rules) == 0 {
        append(out, Chart_Problem{level = .Error, text = "the behaviour has no rules", hint = "add a rule - one WHEN and what to DO about it"})
      }
      for rule in doc.rules {
        if condition_row(rule.condition, 0).kind == .None {
          append(out, Chart_Problem{
            node  = rule.id,
            level = .Error,
            text  = fmt.aprintf("rule '%s' has no WHEN, so nothing can ever select it", rule.label),
            hint  = "give it a condition, or 'always' if it is the fallback",
          })
        }
        if len(rule.steps) == 0 {
          append(out, Chart_Problem{
            node  = rule.id,
            level = .Error,
            text  = fmt.aprintf("rule '%s' has nothing to DO", rule.label),
            hint  = "add a step, or delete the rule",
          })
        }
      }
    }
    if level == .Warning {
      // The list's only unreachability: an unconditional rule shadows everything under it. This is the
      // one mistake the shape still allows, so it is worth naming precisely.
      for rule, i in doc.rules {
        if !rule.enabled || i == len(doc.rules) - 1 {
          continue
        }
        // A `once` rule does NOT shadow, even on `always`. It fires on the rising edge and then latches
        // for as long as the condition stays true - and `always` never goes false - so it runs exactly
        // once and then stands aside forever. That is how a rule list spells "do this at the start",
        // which is what bh_test_vars needs, and the check reported it as dead code.
        if rule.fire_on_edge {
          continue
        }
        if condition_row_count(rule.condition) != 1 || condition_row(rule.condition, 0).kind != .Always {
          continue
        }
        if condition_row(rule.condition, 0).negate {
          continue
        }
        append(out, Chart_Problem{
          node  = doc.rules[i + 1].id,
          level = .Warning,
          text  = fmt.aprintf("rule '%s' above this one is always true, so nothing below it can ever run", rule.label),
          hint  = "an 'always' rule is the fallback - move it to the bottom of the list",
        })
        break
      }
    }
    // A key-triggered rule left as a WHILE rule. Both readings are legitimate - hold-to-run is exactly
    // what `while` is for - so this is a note and never a warning. It is here because the consequence
    // is invisible in the list and surprising the first time: let go of the key and the rule is stopped
    // where it stands, mid-walk or mid-fight, because a level rule ends the moment its WHEN does.
    if level == .Note {
      for rule in doc.rules {
        if !rule.enabled || rule.fire_on_edge {
          continue
        }
        for i in 0 ..< condition_row_count(rule.condition) {
          row := condition_row(rule.condition, i)
          if row.kind != .Key_Pressed || row.negate {
            continue
          }
          append(out, Chart_Problem{
            node  = rule.id,
            level = .Note,
            text  = fmt.aprintf("rule '%s' runs only while you HOLD %s - letting go stops it mid-step", rule.label, row.strs[0] == "" ? "the key" : row.strs[0]),
            hint  = "that is what hold-to-do-this wants; for 'do the whole thing when I tap it', set the rule to 'once, when it starts'",
          })
          break
        }
      }
    }
    // Not a fault - it is a deliberate declaration - but it changes what every targeting step in the
    // behaviour does, and nothing in the list itself shows it. A note is how this pane says "know this
    // about what you are reading".
    if level == .Note && doc.settings.reach_gate == .Off {
      append(out, Chart_Problem{
        level = .Note,
        text  = "this behaviour ignores collision - monsters are picked and approached without checking the path is clear",
        hint  = "written for a map whose floor props do not really block; untick it in the behaviour's settings for anywhere else",
      })
    }
    // Same reasoning, generalised: anything else it states about how it farms overrules your own
    // configuration for as long as it runs, and the rule list does not show that either.
    if level == .Note {
      for &def in SETTINGS {
        if def.tier != .Behaviour || def.id == .Reach_Gate {
          continue
        }
        if stated := behaviour_setting_text(doc.settings, def.id); stated != "" {
          append(out, Chart_Problem{
            level = .Note,
            text  = fmt.tprintf("this behaviour states %s = %s, which wins over your own setting while it runs", def.name, stated),
            hint  = "'settings' shows every option, what it resolves to, and which blocks it affects",
          })
        }
      }
    }
    if level == .Warning {
      lint_route_references(doc, out)
      lint_fence_reference(doc, out)
    }
    for rule in doc.rules {
      // A rule's WHEN is a Script_Condition and a step is a Script_Step, so both go through exactly
      // the argument checks the catalog already drives - see lint_arguments.
      lint_condition_arguments(rule.id, rule.condition, set_names, level, out)
      for s in rule.steps {
        lint_arguments(s, set_names, level, out)
      }
    }
  }
}

// A behaviour that names an area which is not there. Silent at runtime in the worst way: the run starts,
// says so once on a console you may not be looking at, and then farms the WHOLE MAP - which is the exact
// thing naming an area was meant to prevent. A warning rather than an error, for the same reason the
// route one is: a fence is a separate file and may simply not have been drawn on this machine yet.
lint_fence_reference :: proc(doc: ^Behaviour_Doc, out: ^[dynamic]Chart_Problem) {
  if doc.fence == "" {
    return
  }
  probe: Fence
  if !fence_read(&probe, doc.fence) {
    append(out, Chart_Problem{
      level = .Warning,
      text  = fmt.aprintf("this behaviour's area '%s' does not exist, so it would run unfenced", doc.fence),
      hint  = "draw it on the radar (E) and 'fence save', or pick another in the behaviour settings",
    })
  }
  fence_destroy(&probe)
}

// `at_stop 'Watr'`, `in_section 'water'`, `route_goto 'Watr'`: a name that is not on the behaviour's
// route.
//
// This is the one mistake the route vocabulary makes easy, and it is invisible at runtime - the
// condition just never fires, so the rule silently never runs and the behaviour looks like it is
// ignoring a whole section of the map. `route_goto` is worse still: it fails the step, which aborts
// the rest of its rule, so a mistyped pocket name turns "go round again until it is dead" into
// "wander off", which is the exact bug the block was added to fix. Worth a warning rather than an
// error: the route is a separate file that may not be written yet, and half-finished work is a normal
// state to save in.
// A BEHAVIOUR CAN WALK MORE THAN ONE ROUTE, so the names are checked against all of them. `patrol
// <name>` switches the run onto that set, cursor and all (act_patrol_start), which is how one behaviour
// says "walk the road to the shop, then walk back to the dungeon NPC" - two routes, neither of them the
// document's. Checking only doc.route warned "this behaviour has no route" at exactly those behaviours,
// which is both wrong and the kind of wrong that teaches people to ignore the linter.
@(private = "file")
lint_route_names :: proc(names: ^[dynamic]string, raw: string) {
  name := strings.trim_space(raw)
  if name == "" {
    return
  }
  for existing in names {
    if existing == name {
      return
    }
  }
  append(names, name)
}

@(private = "file")
lint_route_references :: proc(doc: ^Behaviour_Doc, out: ^[dynamic]Chart_Problem) {
  uses := false
  // A `patrol @where` picks its route out of a variable at run time. Nothing below can be proved then -
  // not the stop names, and not even "there is a route at all" - so the whole check stands down rather
  // than reporting a route it cannot see as missing.
  unknowable := false
  names := make([dynamic]string)
  lint_route_names(&names, doc.route) // first, so it is the one named in a single-route message

  for rule in doc.rules {
    for i in 0 ..< condition_row_count(rule.condition) {
      #partial switch condition_row(rule.condition, i).kind {
      case .At_Stop, .In_Section, .Route_Done:
        uses = true
      }
    }
    for step in rule.steps {
      if step.op != .Action {
        continue
      }
      #partial switch step.action.kind {
      case .Route_Goto:
        uses = true
      case .Patrol:
        named := strings.trim_space(step.action.strs[0])
        if strings.has_prefix(named, "@") {
          unknowable = true
        } else {
          lint_route_names(&names, named) // "" means the document's, which is already in the list
        }
      }
    }
  }
  if !uses || unknowable {
    return
  }
  if len(names) == 0 {
    append(out, Chart_Problem{
      level = .Warning,
      text  = "a rule asks where the route has got to, but this behaviour has no route",
      hint  = "pick one in the behaviour settings (the gear), name one on a 'patrol' step, or the rule can never fire",
    })
    return
  }
  // Reading the files from the linter is the same call the browser and the editor already make off the
  // draw phase - a waypoints set is not session state and nothing holds a lock over it.
  sets := make([dynamic]Waypoint_Set)
  loaded := make([dynamic]string)
  defer for &set in sets {
    waypoint_set_free(&set)
  }
  for name in names {
    if set, ok := waypoint_read(name); ok {
      append(&sets, set)
      append(&loaded, name)
    } else {
      append(out, Chart_Problem{
        level = .Warning,
        text  = fmt.aprintf("this behaviour walks a route called '%s', which does not exist", name),
        hint  = "draw it on the radar (W) and 'waypoints save', or correct the name",
      })
    }
  }
  if len(sets) == 0 {
    return
  }
  hint := fmt.aprintf("'waypoints load %s' then 'waypoints show' lists what it does have", loaded[0])

  for rule in doc.rules {
    for i in 0 ..< condition_row_count(rule.condition) {
      row := condition_row(rule.condition, i)
      want := strings.trim_space(row.strs[0])
      // An @name is resolved at run time out of a variable, so there is nothing to check here.
      if want == "" || strings.has_prefix(want, "@") {
        continue
      }
      found := false
      what := ""
      #partial switch row.kind {
      case .At_Stop:
        what = "stop"
        search: for set in sets {
          for point in set.waypoints {
            if point.name == want {
              found = true
              break search
            }
          }
        }
      case .In_Section:
        what = "section"
        search_sections: for set in sets {
          for point in set.waypoints {
            if point.section == want {
              found = true
              break search_sections
            }
          }
        }
      case:
        continue
      }
      if !found {
        append(out, Chart_Problem{
          node  = rule.id,
          level = .Warning,
          text  = lint_route_missing(loaded[:], what, want, "so this rule can never fire"),
          hint  = hint,
        })
      }
    }
    // `route_goto` takes EITHER spelling, so it is checked against both - waypoint_find is the same
    // lookup the block itself does at run time, which is what stops the two from disagreeing.
    for step in rule.steps {
      if step.op != .Action || step.action.kind != .Route_Goto {
        continue
      }
      want := strings.trim_space(step.action.strs[0])
      if want == "" || strings.has_prefix(want, "@") {
        continue
      }
      found := false
      for set in sets {
        if _, hit := waypoint_find(set, want); hit {
          found = true
          break
        }
      }
      if !found {
        append(out, Chart_Problem{
          node  = step.id,
          level = .Warning,
          text  = lint_route_missing(loaded[:], "stop or section", want, "so this step always fails"),
          hint  = hint,
        })
      }
    }
  }
}

// One route to blame reads as an accusation; several read as a search that came up empty. Both are
// built here so the two shapes cannot drift apart.
@(private = "file")
lint_route_missing :: proc(loaded: []string, what, want, consequence: string) -> string {
  if len(loaded) == 1 {
    return fmt.aprintf("route '%s' has no %s called '%s', %s", loaded[0], what, want, consequence)
  }
  return fmt.aprintf(
    "no route this behaviour walks (%s) has a %s called '%s', %s",
    strings.join(loaded, ", "), what, want, consequence,
  )
}


// --- arguments -------------------------------------------------------------------------------------

// Every string argument of the step's action and of every condition row. Two passes over the same walk,
// selected by <level>, so the ERROR findings (a blank required field, a key name that is not one) and
// the WARNING ones (an @name nothing sets) stay in their own sections of the report.
@(private = "file")
lint_arguments :: proc(
  s: Script_Step,
  set_names: map[string]bool,
  level: Chart_Problem_Level,
  out: ^[dynamic]Chart_Problem,
) {
  if def := action_def(s.action.kind); def != nil {
    lint_payload(s.id, def.name, def.params, s.action.strs, set_names, level, out)
  }
  lint_condition_arguments(s.id, s.condition, set_names, level, out)
  if s.has_until {
    lint_condition_arguments(s.id, s.until, set_names, level, out)
  }
}

// The same walk over a condition that belongs to no step - a rule's WHEN. Anchored on a Node_Id rather
// than a Script_Step, which is what lets one implementation serve both: a rule and a step share the id
// space, and everything downstream (the Problems tab, the trace strip) addresses by id anyway.
@(private = "file")
lint_condition_arguments :: proc(
  node: Node_Id,
  condition: Script_Condition,
  set_names: map[string]bool,
  level: Chart_Problem_Level,
  out: ^[dynamic]Chart_Problem,
) {
  for i in 0 ..< condition_row_count(condition) {
    r := condition_row(condition, i)
    if def := event_def(r.kind); def != nil {
      lint_payload(node, def.name, def.params, r.strs, set_names, level, out)
    }
  }
}

@(private = "file")
lint_payload :: proc(
  node: Node_Id,
  block: string,
  spec: []Param_Spec,
  strs: [2]string,
  set_names: map[string]bool,
  level: Chart_Problem_Level,
  out: ^[dynamic]Chart_Problem,
) {
  for p, i in spec {
    // A Coord's expression slot is a string argument in every way that matters here: it is where
    // `walk_to @spot` lives, so an @name in it has to be checked like any other. Its EMPTY state is
    // not a blank field though - it means "the numbers next to it are the value" - so it skips the
    // required-and-empty check below rather than reporting a chart that is perfectly filled in.
    if p.kind == .Coord {
      _, expression_slot := param_slots(spec, i)
      if level == .Warning && strs[expression_slot] != "" {
        lint_references(node, strs[expression_slot], set_names, out)
      }
      continue
    }
    if !param_kind_is_str(p.kind) {
      continue
    }
    raw := strs[param_slot(spec, i)]
    if level == .Error && !p.optional && strings.trim_space(raw) == "" {
      append(out, Chart_Problem{
        node  = node,
        level = .Error,
        text  = fmt.aprintf("'%s' needs a %s and the field is empty", block, p.title),
        hint  = p.help,
      })
      continue
    }
    if raw == "" {
      continue
    }
    // A variable NAME field holding "@dir": the mistake the runtime now works around and the linter has
    // to name, because working around it silently is how it stays in the file forever.
    if p.kind == .Var_Name && strings.has_prefix(strings.trim_space(raw), "@") {
      if level == .Error {
        append(out, Chart_Problem{
          node  = node,
          level = .Error,
          text  = fmt.aprintf("'%s' is the NAME field - '%s' would name a variable no @reference can reach", p.title, raw),
          hint  = fmt.aprintf("write it without the @: %s", strings.trim_left(strings.trim_space(raw), "@")),
        })
      }
      continue
    }
    if level == .Warning {
      lint_references(node, raw, set_names, out)
    }
    // A value with an @name in it is whatever the variable turns out to hold, which is not a question
    // this file can answer - every check below has to stand down for one.
    if strings.contains(raw, "@") {
      continue
    }
    #partial switch p.kind {
    case .Key:
      if level == .Error {
        if _, ok := vk_from_name(raw); !ok {
          append(out, Chart_Problem{
            node  = node,
            level = .Error,
            text  = fmt.aprintf("'%s' is not a key name", raw),
            hint  = "try a single letter or digit, or space / enter / esc / tab / f1-f12",
          })
        }
      }
    case .Interaction_Name:
      // A WARNING, not an error, and for a different reason than .Choice's below: the file genuinely
      // may not exist yet. A chart is allowed to be written before the interaction it drives is
      // recorded, exactly as it is allowed to name a route that has not been walked - what is not
      // allowed is finding out at 3am that the name was a typo.
      if level == .Warning && !interaction_exists(raw) {
        append(out, Chart_Problem{
          node  = node,
          level = .Warning,
          text  = fmt.aprintf("no interaction called '%s' is saved", raw),
          hint  = "record it with `wnd record <name>`; `wnd interactions` lists what is there",
          // The one check in this file that reads the disk rather than the document - see the field.
          environmental = true,
        })
      }
    case .Choice:
      // A WARNING, never an error. `choices` is what the block knows about today; a value outside it
      // is more likely to be something this build has not learned than a typo, and a linter that
      // refuses the unfamiliar is one you start ignoring.
      if level == .Warning && !name_list_contains(p.choices, raw) {
        append(out, Chart_Problem{
          node  = node,
          level = .Warning,
          text  = fmt.aprintf("'%s' is not one of the values '%s' knows", raw, p.title),
          hint  = fmt.aprintf("expected one of: %s", strings.join(p.choices, ", ", context.temp_allocator)),
        })
      }
    }
  }
}

// Every @name in <raw> that nothing in this chart sets. A WARNING, never an error: the REPL's own `var`
// command writes the same store, so `var dir D` typed once before the run is a perfectly good way to
// seed one - the linter simply cannot see it, and says what it can see instead.
@(private = "file")
lint_references :: proc(node: Node_Id, raw: string, set_names: map[string]bool, out: ^[dynamic]Chart_Problem) {
  names := make([dynamic]string, 0, 4, context.temp_allocator)
  lint_scan_references(raw, &names)
  for name in names {
    if set_names[name] {
      continue
    }
    append(out, Chart_Problem{
      node  = node,
      level = .Warning,
      text  = fmt.aprintf("nothing in this chart sets '%s', so @%s stays as literal text", name, name),
      hint  = fmt.aprintf("add a 'var' node that sets %s, or set it from the REPL with: var %s <value>", name, name),
    })
  }
}

// Same alphabet expand_vars uses. Kept in step with it by hand rather than exported from engine: a
// linter that accepted a name the expander would not is worse than no linter.
@(private = "file")
lint_name_byte :: proc(c: byte) -> bool {
  return c == '_' || (c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}

// Every variable this chart WRITES. `var`, `add` and `read_value` all create one - `add` at 0 and
// `read_value` at whatever the game says - so all three count as setting it.
//
@(private = "file")
lint_variables_set :: proc(doc: ^Behaviour_Doc) -> map[string]bool {
  out := make(map[string]bool, 8, context.temp_allocator)
  for rule in doc.rules {
    for s in rule.steps {
      #partial switch s.action.kind {
      case .Var, .Add, .Read_Value:
        if name := script_var_name_of(s.action.strs[0]); name != "" {
          out[name] = true
        }
      }
    }
  }
  return out
}

// Every @name <raw> references. The scan expand_vars does, factored out because two callers want it:
// lint_references, which reports the ones nothing sets, and the sub-chart free-variable check, which
// wants the names themselves.
@(private = "file")
lint_scan_references :: proc(raw: string, out: ^[dynamic]string) {
  i := 0
  for i < len(raw) {
    if raw[i] != '@' {
      i += 1
      continue
    }
    if i + 1 < len(raw) && raw[i + 1] == '@' {
      i += 2 // an escaped literal '@', same rule expand_vars follows
      continue
    }
    j := i + 1
    for j < len(raw) && lint_name_byte(raw[j]) {
      j += 1
    }
    if j == i + 1 {
      i += 1 // a bare '@' with nothing after it
      continue
    }
    append(out, raw[i + 1:j])
    i = j
  }
}

// The same set, sorted, as a slice - what the editor's variable-name picker offers. It deliberately
// asks the DOCUMENT rather than the session: the REPL may well have a `dir` set from an hour ago, and
// offering it here would suggest a chart reads something it never writes.
chart_variable_names :: proc(doc: ^Behaviour_Doc, allocator := context.temp_allocator) -> []string {
  set := lint_variables_set(doc)
  out := make([dynamic]string, 0, len(set), allocator)
  for name in set {
    append(&out, name)
  }
  slice.sort(out[:])
  return out[:]
}

// --- the CLI ---------------------------------------------------------------------------------------

// `script lint [<name>]` - the same verdict the editor's Problems tab shows, for a chart you have not
// opened. No argument lints every saved behaviour and every built-in, which is what makes it a
// regression check as well as an authoring one.
script_cmd_lint :: proc(session: ^Session, args: []string) {
  if len(args) == 0 {
    script_lint_all()
    return
  }
  doc, ok := bhv_open(args[0])
  if !ok {
    fmt.eprintfln("script lint: no behaviour named '%s'. 'script list' shows what's available.", args[0])
    return
  }
  defer behaviour_doc_free(&doc)
  problems := script_lint(&doc)
  script_print_problems(doc.name, script_doc_size_text(&doc), problems)
}

script_doc_size_text :: proc(doc: ^Behaviour_Doc) -> string {
  n := len(doc.rules)
  return fmt.tprintf("%d rule%s", n, n == 1 ? "" : "s")
}

// "Clean" means no errors and no warnings. Notes do NOT make a chart dirty - they are things that are
// true and legitimate, and counting them against a chart would mean `auto` never reads as clean.
@(private = "file")
script_print_problems :: proc(name: string, size: string, problems: []Chart_Problem) {
  errors := script_lint_count(problems, .Error)
  warnings := script_lint_count(problems, .Warning)
  notes := script_lint_count(problems, .Note)
  if errors + warnings == 0 {
    fmt.printfln("%s: clean (%s%s).", name, size, notes > 0 ? fmt.tprintf(", %d note(s)", notes) : "")
  } else {
    fmt.printfln("%s: %s, %d error(s), %d warning(s), %d note(s):", name, size, errors, warnings, notes)
  }
  for p in problems {
    where_at := p.node == 0 ? "whole" : fmt.tprintf("#%d", u32(p.node))
    fmt.printfln("  %-8s %-10s %s", CHART_PROBLEM_LEVEL_NAMES[p.level], where_at, p.text)
    if p.hint != "" {
      fmt.printfln("           %-10s -> %s", "", p.hint)
    }
  }
}

// Every behaviour the tool can run: every saved file, plus the hidden verification set. Prints one line
// per clean behaviour and the full report for anything that is not.
@(private = "file")
script_lint_all :: proc() {
  names := make([dynamic]string, context.temp_allocator)
  defer delete(names)
  for &d in TEST_BEHAVIOURS {
    append(&names, d.name)
  }
  for n in bhv_list_names() {
    already := false
    for existing in names {
      if existing == n {
        already = true // a saved file named like a verification fixture: bhv_open returns the file
        break
      }
    }
    if !already {
      append(&names, n)
    }
  }
  total_errors, total_warnings, dirty := 0, 0, 0
  for n in names {
    doc, ok := bhv_open(n)
    if !ok {
      continue
    }
    problems := script_lint(&doc)
    errors := script_lint_count(problems, .Error)
    warnings := script_lint_count(problems, .Warning)
    total_errors += errors
    total_warnings += warnings
    if errors + warnings > 0 {
      dirty += 1
      script_print_problems(doc.name, script_doc_size_text(&doc), problems)
    } else {
      notes := script_lint_count(problems, .Note)
      fmt.printfln("%s: clean (%s%s).", doc.name, script_doc_size_text(&doc), notes > 0 ? fmt.tprintf(", %d note(s)", notes) : "")
    }
    behaviour_doc_free(&doc)
  }
  fmt.printfln(
    "%d behaviour(s) linted: %d with something to fix, %d error(s), %d warning(s) in total.",
    len(names), dirty, total_errors, total_warnings,
  )
}
