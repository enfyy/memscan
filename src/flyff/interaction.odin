package flyff

import "core:fmt"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:sync"
import "core:time"

import "../engine"

// ============================================================================
// NPC interactions: recorded once, replayed for ever
//
// `wnd` can read the client's window tree and press one control. This is the layer that turns a
// sequence of those into a thing with a name. The whole design falls out of what `wnd watch` already
// reports, because a captured transcript contains both halves of a replayable script:
//
//     * PUSH  [5][1][10] id=192  "Fast weapon dust"     <- a CAUSE   -> an action step
//     + OPEN  [15]       id=2061 "Fast Weapon Dust"     <- an EFFECT -> a wait step
//     * PUSH  [15][3]    id=1334 "Button"               <- a CAUSE   -> an action step
//     (everything closes)                               <- an EFFECT -> a wait step
//
// Pushes are what a person did; opens, closes, shows and hides are what the client did about it. So the
// recorder writes the pushes as steps and the state changes as WAITS, and a replay is self-synchronising
// against server latency without a single hardcoded sleep. The waits cost nothing extra to capture -
// they were already in the transcript.
//
// WHY THE IDS AND NOT THE PATHS. The mover menu is rebuilt from a pool on every open: the same
// CWndButton objects get their id AND title rewritten, so neither the address, the child index nor the
// path survives to the next NPC. Menu entry ids do survive - they index the server's own
// Character::m_abMoverMenu, loaded from character.txt - so those go in the file as numbers. Control ids
// inside a window are stable too but repeat BETWEEN windows (326 is both "From bags" and "Lock XP"), and
// the confirm button of the reference window has no title at all, so a control is written as an id
// scoped by its top-level window's title.
//
// On disk at <exe-dir>/interactions/<name>.npc, one file per interaction, exactly like waypoints and
// fences. Line-oriented and tolerant, and `version 1` is mandatory - there is no v0 to be compatible
// with, and a file without the line is refused by name rather than half-read.
// ============================================================================

INTERACTION_EXT :: ".npc"
INTERACTION_VERSION :: 1

// How long a `wait` step gives the client before giving up. Generous: the thing being waited on is a
// server round trip, and the failure mode we care about is "it never happened", not "it was slow".
INTERACTION_WAIT_DEFAULT :: 5.0

// A wait must not spin the CPU, and it must not hold exec_mutex while it idles - `wnd play` runs from
// the REPL with the watcher and possibly the radar wanting the lock.
INTERACTION_POLL_MS :: 30

// ============================================================================
// Types
// ============================================================================

Interaction_Step_Kind :: enum {
  Menu, // answer the NPC mover menu with an entry id
  Press, // press a control
  Select, // put a list/combo row under the parent's nose, then notify
  Check, // make sure a tick-box is on/off - does nothing if it already is
  Close, // make sure a window is shut - does nothing if it already is
  Wait_Window, // block until a window opens / closes / shows / hides
  Wait_Time, // block for a fixed duration (only ever written by hand)
}

// What a Wait_Window step is waiting FOR. Open/Close are about the object existing at all; Show/Hide are
// about m_bVisible on an object that stays alive either way - the NPC menu does the latter, which is why
// both pairs exist rather than just one.
Interaction_Wait :: enum {
  Open,
  Close,
  Show,
  Hide,
}

Interaction_Step :: struct {
  kind:    Interaction_Step_Kind,
  id:      u32, // Menu: the entry id. Press/Select/Check: the control id.
  scope:   string, // owned; the top-level window's title, or "" for "anywhere"
  label:   string, // owned; what the thing was CALLED when recorded - a comment that survives round trips
  row:     int, // Select
  // Select ONLY, and only for a control the structural search cannot recognise: write the row straight
  // to this byte offset inside the control instead of locating m_nCurSelect. 0 = unset, which is safe as
  // a sentinel because offset 0 is the vtable pointer and can never be a selection field.
  //
  // WHY A RECORDING NEEDS THIS AT ALL. `wnd select --at` has always existed as the escape hatch for a
  // control the search does not recognise - but a RECORDING could not carry it, so the escape hatch
  // stopped at the command line and never reached a replay. CWndLoginList is the case that proved it:
  // it keeps its selection in the inherited CWndListBox m_nCurSelect (+0x140) while drawing its rows
  // from its PARENT's vector, so the inherited item array is empty and wnd_listbox_at - which requires a
  // non-empty array - cannot find it. The offset is knowable, just not discoverable.
  at_offset: i64,
  on:      bool, // Check: the state to END UP in, not the state to apply
  wait:    Interaction_Wait,
  seconds: f64, // Wait_Time
}

Interaction :: struct {
  name:  string, // owned; the file basename, "" until saved
  desc:  string, // owned
  // What was selected when this was recorded. Advisory only: replay checks that SOMETHING is selected,
  // because that is the half CWndWorld::OnCommand actually gates on, and leaves choosing the right NPC
  // to whatever is driving (a chart targets it first).
  focus: string, // owned
  steps: [dynamic]Interaction_Step,
}

@(rodata)
INTERACTION_WAIT_NAMES := [Interaction_Wait]string {
  .Open  = "open",
  .Close = "close",
  .Show  = "show",
  .Hide  = "hide",
}

interaction_wait_from_name :: proc(s: string) -> (Interaction_Wait, bool) {
  for name, kind in INTERACTION_WAIT_NAMES {
    if name == s {
      return kind, true
    }
  }
  return .Open, false
}

// ============================================================================
// Lifetime
// ============================================================================

interaction_free :: proc(interaction: ^Interaction) {
  for step in interaction.steps {
    delete(step.scope)
    delete(step.label)
  }
  delete(interaction.steps)
  delete(interaction.name)
  delete(interaction.desc)
  delete(interaction.focus)
  interaction^ = {}
}

@(private = "file")
clone_or_empty :: proc(s: string) -> string {
  return s == "" ? "" : strings.clone(s)
}

// ============================================================================
// Paths
// ============================================================================

interaction_dir_path :: proc(allocator := context.temp_allocator) -> string {
  exe := os.args[0]
  slash := strings.last_index_any(exe, "\\/")
  dir := slash >= 0 ? exe[:slash] : "."
  return fmt.aprintf("%s/interactions", dir, allocator = allocator)
}

interaction_file_path :: proc(name: string, allocator := context.temp_allocator) -> string {
  return fmt.aprintf("%s/%s%s", interaction_dir_path(allocator), name, INTERACTION_EXT, allocator = allocator)
}

interaction_exists :: proc(name: string) -> bool {
  return os.exists(interaction_file_path(name))
}

// Every saved interaction, in the order the directory hands them over. Names are TEMP-allocated, and
// this is what the editor's Interaction_Name field offers while you type.
interaction_list_names :: proc(allocator := context.temp_allocator) -> []string {
  out := make([dynamic]string, allocator)
  infos, err := os.read_all_directory_by_path(interaction_dir_path(), context.temp_allocator)
  if err != nil {
    return out[:]
  }
  for info in infos {
    if strings.has_suffix(info.name, INTERACTION_EXT) {
      append(&out, strings.clone(strings.trim_suffix(info.name, INTERACTION_EXT), allocator))
    }
  }
  return out[:]
}

// ============================================================================
// Write
// ============================================================================

// A title goes in single quotes, the same convention .bhv payload lines use, so bhv_tokens reads it
// back whole. An embedded quote would break that, so it is dropped rather than escaped: these strings
// are window titles from the client, and a lossy label is better than an unparseable file.
@(private = "file")
write_quoted :: proc(b: ^strings.Builder, s: string) {
  fmt.sbprint(b, " '")
  for r in s {
    if r != '\'' {
      fmt.sbprint(b, r)
    }
  }
  fmt.sbprint(b, "'")
}

// ONE step as its file line, newline included. Split out from interaction_serialize because the
// recorder echoes each step as it lands, and a second renderer for that would be a second thing to
// keep in step with the parser.
interaction_step_write :: proc(step: Interaction_Step, b: ^strings.Builder) {
  switch step.kind {
  case .Menu:
    fmt.sbprintf(b, "menu %d", step.id)
  case .Press:
    fmt.sbprintf(b, "press #%d", step.id)
    if step.scope != "" {
      fmt.sbprint(b, " in")
      write_quoted(b, step.scope)
    }
  case .Select:
    fmt.sbprintf(b, "select #%d", step.id)
    if step.scope != "" {
      fmt.sbprint(b, " in")
      write_quoted(b, step.scope)
    }
    fmt.sbprintf(b, " row %d", step.row)
    if step.at_offset != 0 {
      fmt.sbprintf(b, " at 0x%X", step.at_offset)
    }
  case .Check:
    fmt.sbprintf(b, "check #%d", step.id)
    if step.scope != "" {
      fmt.sbprint(b, " in")
      write_quoted(b, step.scope)
    }
    fmt.sbprintf(b, " %s", step.on ? "on" : "off")
  case .Close:
    fmt.sbprint(b, "close")
    write_quoted(b, step.scope)
  case .Wait_Window:
    fmt.sbprintf(b, "wait %s", INTERACTION_WAIT_NAMES[step.wait])
    write_quoted(b, step.scope)
  case .Wait_Time:
    fmt.sbprintf(b, "wait %v", step.seconds)
  }
  // The label is a COMMENT, never an argument: it is what the control was called when this was
  // recorded, and the menu rewrites its entries' titles from a pool, so it is documentation that has
  // already been overtaken rather than anything a replay may act on.
  if step.label != "" {
    fmt.sbprintf(b, "   # %s", step.label)
  }
  fmt.sbprintln(b, "")
}

interaction_serialize :: proc(interaction: ^Interaction, b: ^strings.Builder) {
  fmt.sbprintln(b, "# memscan npc interaction")
  fmt.sbprintfln(b, "version %d", INTERACTION_VERSION)
  if interaction.desc != "" {
    fmt.sbprintfln(b, "desc %s", interaction.desc)
  }
  if interaction.focus != "" {
    fmt.sbprint(b, "focus")
    write_quoted(b, interaction.focus)
    fmt.sbprintln(b, "")
  }
  for step in interaction.steps {
    interaction_step_write(step, b)
  }
}

interaction_save :: proc(interaction: ^Interaction, name: string) -> bool {
  if !bhv_name_ok(name) {
    fmt.eprintfln("interaction save: '%s' is not a usable name - %s.", name, BHV_NAME_RULE)
    return false
  }
  os.make_directory(interaction_dir_path()) // ignore "already exists"
  b := strings.builder_make(context.temp_allocator)
  interaction_serialize(interaction, &b)
  path := interaction_file_path(name)
  if err := os.write_entire_file(path, transmute([]byte)strings.to_string(b)); err != nil {
    fmt.eprintfln("interaction save: write failed (%v): %s", err, path)
    return false
  }
  delete(interaction.name)
  interaction.name = strings.clone(name)
  return true
}

// ============================================================================
// Read
// ============================================================================

// Everything after a comment '#' goes. The writer puts the recorded label there, so a file survives a
// trip through a human's editor without the labels turning into arguments.
//
// A '#' only opens a comment when it is SPACED ON BOTH SIDES (or opens the line). That rule exists
// because the file spells a control id `#1334`, the same way the REPL does - so the two uses of the
// character are told apart by the space after it, and the writer always emits one.
@(private = "file")
strip_comment :: proc(line: string) -> string {
  cut := len(line)
  in_quotes := false
  for i in 0 ..< len(line) {
    if line[i] == '\'' {
      in_quotes = !in_quotes
      continue
    }
    if in_quotes || line[i] != '#' {
      continue
    }
    opens := i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t'
    closes := i + 1 >= len(line) || line[i + 1] == ' ' || line[i + 1] == '\t'
    if opens && closes {
      cut = i
      break
    }
  }
  return strings.trim_space(line[:cut])
}

// `#327` or `327` - both mean the control id. The '#' is what the REPL spells it with, so the file
// accepts the same thing rather than making the two surfaces disagree.
@(private = "file")
parse_control_id :: proc(token: string) -> (u32, bool) {
  text := strings.has_prefix(token, "#") ? token[1:] : token
  v, ok := strconv.parse_int(text)
  if !ok || v < 0 {
    return 0, false
  }
  return u32(v), true
}

// One parse problem, named by line. Quiet mode is for enumerating the directory (`wnd interactions`),
// where an unreadable file is a row rather than a wall of complaints; naming a file directly stays loud.
//
// Takes a finished string rather than a format and `..any`: builder.odin declares a package-level proc
// called `any` (the rule builder's any-of helper), which shadows the builtin type throughout flyff.
@(private = "file")
complain :: proc(quiet: bool, line_number: int, message: string) {
  if quiet {
    return
  }
  fmt.eprintfln("interaction line %d: %s", line_number, message)
}

interaction_deserialize :: proc(
  name, text: string,
  quiet := false,
) -> (
  interaction: Interaction,
  ok: bool,
) {
  // split_lines_iterator advances what it is given, so it needs a local to chew through.
  rest := text
  out: Interaction
  out.name = strings.clone(name)
  out.steps = make([dynamic]Interaction_Step)
  version_seen := false
  failed := false

  line_number := 0
  for raw in strings.split_lines_iterator(&rest) {
    line_number += 1
    line := strip_comment(raw)
    if line == "" {
      continue
    }
    tokens := bhv_tokens(line)
    if len(tokens) == 0 {
      continue
    }
    switch tokens[0] {
    case "version":
      if len(tokens) < 2 {
        complain(quiet, line_number, "version needs a number")
        failed = true
        continue
      }
      v, parsed := strconv.parse_int(tokens[1])
      if !parsed || v != INTERACTION_VERSION {
        complain(
          quiet,
          line_number,
          fmt.tprintf("this reader only knows version %d, not '%s'", INTERACTION_VERSION, tokens[1]),
        )
        failed = true
        continue
      }
      version_seen = true
    case "desc":
      // Free text to end of line, so it is taken from the line rather than the tokens.
      out.desc = strings.clone(strings.trim_space(line[len("desc"):]))
    case "focus":
      if len(tokens) >= 2 {
        out.focus = strings.clone(tokens[1])
      }
    case "menu":
      if len(tokens) < 2 {
        complain(quiet, line_number, "menu needs an entry id")
        failed = true
        continue
      }
      id, parsed := parse_control_id(tokens[1])
      if !parsed {
        complain(quiet, line_number, fmt.tprintf("'%s' is not a menu entry id", tokens[1]))
        failed = true
        continue
      }
      append(&out.steps, Interaction_Step{kind = .Menu, id = id})
    case "press", "select", "check":
      if len(tokens) < 2 {
        complain(quiet, line_number, fmt.tprintf("%s needs a control id", tokens[0]))
        failed = true
        continue
      }
      id, parsed := parse_control_id(tokens[1])
      if !parsed {
        complain(quiet, line_number, fmt.tprintf("'%s' is not a control id", tokens[1]))
        failed = true
        continue
      }
      kind := Interaction_Step_Kind.Press
      switch tokens[0] {
      case "select":
        kind = .Select
      case "check":
        kind = .Check
      }
      step := Interaction_Step {
        kind = kind,
        id   = id,
        row  = -1,
      }
      // `in <window>`, `row <n>` and on/off in any order, so none of them is positional.
      said_state := false
      i := 2
      for i < len(tokens) {
        switch tokens[i] {
        case "in":
          if i + 1 < len(tokens) {
            i += 1
            step.scope = strings.clone(tokens[i])
          }
        case "row":
          if i + 1 < len(tokens) {
            i += 1
            if v, row_ok := strconv.parse_int(tokens[i]); row_ok && v >= 0 {
              step.row = v
            }
          }
        case "at":
          if i + 1 < len(tokens) {
            i += 1
            if v, at_ok := engine.parse_addr(tokens[i]); at_ok {
              step.at_offset = i64(v)
            }
          }
        case "on":
          step.on, said_state = true, true
        case "off":
          step.on, said_state = false, true
        }
        i += 1
      }
      if step.kind == .Select && step.row < 0 {
        complain(quiet, line_number, "select needs `row <n>`")
        delete(step.scope)
        failed = true
        continue
      }
      // No default for check: "check #534" would read as "toggle it", which is the one thing this verb
      // exists NOT to mean. Say which end state you want.
      if step.kind == .Check && !said_state {
        complain(quiet, line_number, "check needs `on` or `off`")
        delete(step.scope)
        failed = true
        continue
      }
      append(&out.steps, step)
    case "close":
      if len(tokens) < 2 || tokens[1] == "" {
        complain(quiet, line_number, "close needs a window title")
        failed = true
        continue
      }
      append(&out.steps, Interaction_Step{kind = .Close, scope = strings.clone(tokens[1])})
    case "wait":
      if len(tokens) < 2 {
        complain(quiet, line_number, "wait needs `open|close|show|hide <window>` or a number of seconds")
        failed = true
        continue
      }
      if kind, known := interaction_wait_from_name(tokens[1]); known {
        if len(tokens) < 3 || tokens[2] == "" {
          complain(quiet, line_number, fmt.tprintf("wait %s needs a window title", tokens[1]))
          failed = true
          continue
        }
        append(&out.steps, Interaction_Step{kind = .Wait_Window, wait = kind, scope = strings.clone(tokens[2])})
        continue
      }
      seconds, parsed := strconv.parse_f64(tokens[1])
      if !parsed || seconds <= 0 {
        complain(
          quiet,
          line_number,
          fmt.tprintf("'%s' is neither open/close/show/hide nor a number of seconds", tokens[1]),
        )
        failed = true
        continue
      }
      append(&out.steps, Interaction_Step{kind = .Wait_Time, seconds = seconds})
    case:
      complain(quiet, line_number, fmt.tprintf("unknown directive '%s'", tokens[0]))
      failed = true
    }
  }

  if !version_seen {
    if !quiet {
      fmt.eprintln("interaction: no `version` line - this is not a memscan interaction file.")
    }
    failed = true
  }
  if failed {
    interaction_free(&out)
    return {}, false
  }
  return out, true
}

interaction_load :: proc(name: string, quiet := false) -> (interaction: Interaction, ok: bool) {
  path := interaction_file_path(name)
  data, err := os.read_entire_file(path, context.temp_allocator)
  if err != nil {
    if !quiet {
      fmt.eprintfln("interaction '%s': cannot read %s. `wnd interactions` lists what is saved.", name, path)
    }
    return {}, false
  }
  loaded, parsed := interaction_deserialize(name, string(data), quiet)
  if !parsed {
    if !quiet {
      fmt.eprintfln("interaction '%s' was not loaded (see the problems above): %s", name, path)
    }
    return {}, false
  }
  return loaded, true
}

// ============================================================================
// Recording
// ============================================================================

// What the transform needs to carry across the watch callbacks. It is a pointer through `user` rather
// than a package global because a recorder is a thing you have one of at a time by accident, not by
// design, and a global would make that accident silent.
@(private = "file")
Recorder :: struct {
  interaction: ^Interaction,
  session:     ^Session,
  echo:        bool, // print each step as it lands, so a capture is watchable
}

// The title a control should be scoped by: its TOP-LEVEL ancestor (a direct child of the root). That is
// the window a person would name, and the only one whose title is worth writing down - the intermediate
// containers are untitled panels.
@(private = "file")
top_level_title :: proc(nodes: []Wnd_Node, address: uintptr) -> string {
  window, found := wnd_owning_window(nodes, address)
  if !found {
    return ""
  }
  return window.title
}

// Is this node inside the NPC mover menu? A menu entry is answered with `wnd menu <id>` rather than
// pressed, because the menu is rebuilt from a pool and its objects are not stable between NPCs.
@(private = "file")
inside_mover_menu :: proc(nodes: []Wnd_Node, address: uintptr) -> bool {
  current := address
  for _ in 0 ..< WND_MAX_DEPTH + 1 {
    for node in nodes {
      if node.address != current {
        continue
      }
      if node.id == WND_MENU_ID && node.depth == 2 {
        return true
      }
      current = node.parent
      break
    }
    if current < 0x10000 {
      break
    }
  }
  return false
}

@(private = "file")
recorder_append :: proc(recorder: ^Recorder, step: Interaction_Step) {
  append(&recorder.interaction.steps, step)
  if recorder.echo {
    b := strings.builder_make(context.temp_allocator)
    interaction_step_write(step, &b)
    fmt.printf("  %s", strings.to_string(b))
  }
}

// Write down how the tick-boxes stood, just before a press that depends on them.
//
// A watcher can only see CHANGES, but "make sure Include Bag Items is on" is a STATE. These windows
// remember their settings between visits, so the boxes are usually already right while you record and
// nothing changes at all - and the recording that comes out quietly depends on a setting it never
// mentions. It replays correctly today and does the wrong thing the day someone unticks one by hand.
//
// So every press captures the boxes in its own window first. That is where they belong in the file
// (immediately before the button that consumes them) and it makes the recording say what it needs
// rather than assume it. Boxes already stated the same way are not repeated - a window pressed twice
// does not restate itself.
@(private = "file")
record_window_checks :: proc(recorder: ^Recorder, session: ^Session, nodes: []Wnd_Node, address: uintptr) {
  window, found := wnd_owning_window(nodes, address)
  if !found {
    return
  }
  for candidate in wnd_scope(nodes, window) {
    checked, is_box := wnd_button_check(session, candidate)
    if !is_box {
      continue
    }
    stated := false
    for existing in recorder.interaction.steps {
      if existing.kind == .Check && existing.id == candidate.id && existing.on == checked {
        stated = true
        break
      }
    }
    if stated {
      continue
    }
    recorder_append(
      recorder,
      Interaction_Step {
        kind = .Check,
        id = candidate.id,
        on = checked,
        scope = strings.clone(window.title),
        label = strings.clone(candidate.title),
      },
    )
  }
}

// Throw away waits for windows the interaction never touches.
//
// THE PROBLEM THIS SOLVES, measured on the first real capture of a dungeon entry: the recorder writes a
// wait for EVERY top-level window that opens or closes while it is running, because at the moment it
// sees one it cannot know whether the interaction will go on to use it. Most of the time that is right -
// a dialog opens because of the press before it. But the press that entered the dungeon also tore down
// and rebuilt the whole HUD, so the file came back carrying `Display Quest Goal` and `Bestiary Tracker`,
// which the person recording never so much as looked at.
//
// THE RULE. A wait earns its place if some ACTION step names the same window. That is the causal link
// the recorder cannot see live but can see once the capture is over: a window that gets pressed, picked
// in, ticked in or closed is part of the interaction, and one that merely happened is scenery.
//
// It is a filter and not a warning because a bystander wait is not merely untidy - an `open` wait for a
// window that will not open next time is five seconds of nothing followed by a failed step, and the
// login screen (a whole UI torn down and rebuilt) produces those by the dozen. Dropped ones are counted
// out loud rather than removed silently, so a wait that WAS wanted is visible and can be typed back in.
@(private = "file")
recorder_drop_bystander_waits :: proc(interaction: ^Interaction) {
  acted_on := make(map[string]bool, 8, context.temp_allocator)
  for step in interaction.steps {
    #partial switch step.kind {
    case .Press, .Select, .Check, .Close:
      if step.scope != "" {
        acted_on[step.scope] = true
      }
    }
  }
  kept := make([dynamic]Interaction_Step, 0, len(interaction.steps))
  dropped := 0
  for step in interaction.steps {
    if step.kind == .Wait_Window && !acted_on[step.scope] {
      fmt.printfln("  (dropped: wait %s '%s' - nothing in the recording touches it)", INTERACTION_WAIT_NAMES[step.wait], step.scope)
      delete(step.scope)
      delete(step.label)
      dropped += 1
      continue
    }
    append(&kept, step)
  }
  if dropped > 0 {
    delete(interaction.steps)
    interaction.steps = kept
  } else {
    delete(kept)
  }
}

@(private = "file")
record_event :: proc(session: ^Session, event: Wnd_Watch_Event, nodes: []Wnd_Node, user: rawptr) {
  recorder := cast(^Recorder)user
  switch event.kind {
  case .Push:
    // The click on the NPC itself lands on the 3D world window, which is not a control and cannot be
    // replayed as one. It becomes the `focus` line instead: what mattered about it is that something
    // was selected, and the caller is what decides WHAT.
    if event.depth <= 1 {
      if recorder.interaction.focus == "" {
        if name, known := interaction_focus_name(session); known {
          recorder.interaction.focus = strings.clone(name)
          if recorder.echo {
            fmt.printfln("  focus '%s'", name)
          }
        }
      }
      return
    }
    if inside_mover_menu(nodes, event.address) {
      recorder_append(recorder, Interaction_Step{kind = .Menu, id = event.id, label = strings.clone(event.title)})
      return
    }
    // A tick-box push is NOT a press step. Clicking one raises both a PUSH and a state change, and
    // recording both would write "press it" next to "make sure it is on" - and the press, replayed,
    // toggles the box the check step just settled. The .Check event is the whole story for these.
    for node in nodes {
      if node.address == event.address && node.style & WND_STYLE_CHECK != 0 {
        return
      }
    }
    // Clicking a title bar's [x] is "close that window", not "press #10000". Recorded as a press it
    // would scope to the CWndTitleBar - titled "fuck" on this client - and read as nonsense.
    if window, closes := wnd_window_closed_by(nodes, event.address); closes {
      recorder_append(recorder, Interaction_Step{kind = .Close, scope = strings.clone(window.title)})
      return
    }
    record_window_checks(recorder, session, nodes, event.address)
    recorder_append(
      recorder,
      Interaction_Step {
        kind = .Press,
        id = event.id,
        scope = strings.clone(top_level_title(nodes, event.address)),
        label = strings.clone(event.title),
      },
    )
  case .Check:
    // A tick-box records as the state it ENDED in, not as the click. That is the whole point: replaying
    // "click it" would toggle a box that is already right, and these windows remember their settings
    // between visits. Ticking it twice while recording collapses to one step saying where it landed.
    want := event.row == 1
    steps := recorder.interaction.steps
    if len(steps) > 0 {
      last := &recorder.interaction.steps[len(steps) - 1]
      if last.kind == .Check && last.id == event.id {
        last.on = want
        if recorder.echo {
          fmt.printfln("  (-> %s)", want ? "on" : "off")
        }
        return
      }
    }
    recorder_append(
      recorder,
      Interaction_Step {
        kind = .Check,
        id = event.id,
        on = want,
        scope = strings.clone(top_level_title(nodes, event.address)),
        label = strings.clone(event.title),
      },
    )
  case .Select:
    // Deselecting is not a step. A replay reproduces "pick row N", and -1 means nothing is picked -
    // which is the state the guard exists to keep a confirm out of, not one to write into a file.
    if event.row < 0 {
      return
    }
    // Only the LAST selection in a window matters: clicking around before settling leaves a trail of
    // picks, and replaying all of them would just be slower. Replace a pending pick on the same control.
    steps := recorder.interaction.steps
    if len(steps) > 0 {
      last := &recorder.interaction.steps[len(steps) - 1]
      if last.kind == .Select && last.id == event.id {
        last.row = event.row
        if recorder.echo {
          fmt.printfln("  (row -> %d)", event.row)
        }
        return
      }
    }
    recorder_append(
      recorder,
      Interaction_Step {
        kind = .Select,
        id = event.id,
        row = event.row,
        scope = strings.clone(top_level_title(nodes, event.address)),
        label = strings.clone(event.title),
      },
    )
  case .Open, .Close, .Show, .Hide:
    // Only TOP-LEVEL windows become waits. A window appearing brings its whole subtree with it - the
    // reference capture shows three OPENs for one window - and waiting on the container is both the
    // thing a person would say and the only part with a title worth writing down.
    if event.depth > 1 || event.title == "" {
      return
    }
    wait: Interaction_Wait
    switch event.kind {
    case .Open:
      wait = .Open
    case .Close:
      wait = .Close
    case .Show:
      wait = .Show
    case .Hide:
      wait = .Hide
    case .Push, .Text, .Text_Muted, .Select, .Check:
      return
    }
    // A wait that repeats the one before it says nothing new.
    steps := recorder.interaction.steps
    if len(steps) > 0 {
      last := steps[len(steps) - 1]
      if last.kind == .Wait_Window && last.wait == wait && last.scope == event.title {
        return
      }
    }
    recorder_append(recorder, Interaction_Step{kind = .Wait_Window, wait = wait, scope = strings.clone(event.title)})
  case .Text, .Text_Muted:
  // The menu rewrites its entries' titles in place on every open. That is noise here: the ids are what
  // gets replayed, and a title change is not something a replay could act on anyway.
  }
}

// The selected object's name, for the advisory `focus` line. Unknown rather than empty when the pins it
// needs are missing, so a recording never claims an NPC it could not read.
interaction_focus_name :: proc(session: ^Session) -> (string, bool) {
  focus, known := wnd_menu_focus(session)
  if !known || focus == 0 || session.layout.name_off == 0 {
    return "", false
  }
  name, read_ok := engine.read_obj_name(
    session.proc_info.handle,
    session.ptr_size,
    focus,
    session.layout.name_off,
  )
  return name, read_ok && name != ""
}

// ============================================================================
// Replay
// ============================================================================

// One step against the live client. Returns false and has already said why on failure.
//
// Split out from the loop because there are two callers with different jobs: `wnd play` runs the whole
// thing to completion from the REPL, and the `npc_run` block runs exactly one step per behaviour tick
// so that a higher-priority rule can still cut in mid-interaction.
interaction_step_run :: proc(session: ^Session, interaction: ^Interaction, step: Interaction_Step, dry: bool) -> bool {
  switch step.kind {
  case .Menu:
    if dry {
      fmt.printfln("  would answer the NPC menu with id %d", step.id)
      return true
    }
    menu, found := interaction_mover_menu(session)
    if !found {
      return false
    }
    if focus, known := wnd_menu_focus(session); known && focus == 0 {
      fmt.eprintln("  nothing is selected, so the menu answer would be ignored (CWndWorld::OnCommand")
      fmt.eprintln("  returns immediately when GetObjFocus() is NULL). Target the NPC first.")
      return false
    }
    if step.id > WND_MENU_ID_MAX {
      // Same hard guard `wnd menu` carries: this number indexes a fixed array inside the client.
      fmt.eprintfln("  menu id %d is out of range - refusing (it indexes Character::m_abMoverMenu).", step.id)
      return false
    }
    return remote_wnd_press(session, menu.parent, menu.address, step.id, false, true)
  case .Press:
    node, found := interaction_resolve_control(session, step)
    if !found {
      return false
    }
    interaction_note_empty_selection(session, interaction, step, node)
    if dry {
      fmt.printfln("  would press %s", wnd_format_node(node))
      return true
    }
    return remote_wnd_press(session, node.parent, node.address, node.id, true, true)
  case .Select:
    node, found := interaction_resolve_control(session, step)
    if !found {
      return false
    }
    if dry {
      fmt.printfln("  would select row %d of %s", step.row, wnd_format_node(node))
      return true
    }
    return interaction_select(session, node, step.row, step.at_offset)
  case .Check:
    node, found := interaction_resolve_control(session, step)
    if !found {
      return false
    }
    if dry {
      now, readable := wnd_button_check(session, node)
      switch {
      case !readable:
        fmt.eprintfln("  #%d is NOT a tick-box - this step would fail.", step.id)
      case now == step.on:
        fmt.printfln("  #%d is already %s - would leave it alone", step.id, step.on ? "ON" : "OFF")
      case:
        fmt.printfln("  would turn #%d %s (it is %s)", step.id, step.on ? "ON" : "OFF", now ? "ON" : "OFF")
      }
      return readable
    }
    changed, done := wnd_button_set_check(session, node, step.on)
    if !done {
      return false
    }
    if changed {
      fmt.printfln("  turned #%d %s", step.id, step.on ? "ON" : "OFF")
    } else {
      fmt.printfln("  #%d was already %s", step.id, step.on ? "ON" : "OFF")
    }
    return true
  case .Close:
    nodes, tree_ok := wnd_require_tree(session)
    if !tree_ok {
      return false
    }
    // Already shut is DONE, not failed - same reasoning as a tick-box that is already right. An
    // interaction that half-ran and is being retried must not trip over the windows it did close.
    window, open := interaction_resolve_scope(nodes, step.scope)
    if !open {
      fmt.printfln("  '%s' is already closed", step.scope)
      return true
    }
    button, has_close := wnd_close_button_of(nodes, window)
    if !has_close {
      fmt.eprintfln("  '%s' has no title-bar [x] to press - it cannot be closed this way.", step.scope)
      return false
    }
    if dry {
      fmt.printfln("  would close '%s' via %s", step.scope, wnd_format_node(button))
      return true
    }
    if !remote_wnd_press(session, button.parent, button.address, button.id, true, true) {
      return false
    }
    fmt.printfln("  closed '%s'", step.scope)
    return true
  case .Wait_Window, .Wait_Time:
    // Waits are driven by the caller's loop, which owns the clock and the mutex.
    return true
  }
  return false
}

// Would this press land in a dialog whose item grid has nothing picked? Say so, and press anyway.
//
// This WAS a refusal, on the theory that pressing confirm with an empty m_dwSelectAry is what killed a
// client - GetSelectedItem(0) on an empty CDWordArray is a NULL index, and that read is real. It was
// the wrong call for two measured reasons:
//
//   1. The dialog it was aimed at never takes that path. CWndRarityMultiExtraction::OnChildNotify
//      answers its confirm out of its OWN std::vector at this+0x166C, which the window fills from the
//      bags the moment it opens, and never reads the CWndItemCtrl's selection at all. Its grid sits
//      permanently "empty" by these fields, so the refusal blocked the one interaction we have - a
//      false positive on the real case, every single time.
//   2. The client's actual cause of death was the trampoline host, which is fixed elsewhere.
//
// So the hazard is real in general and absent here, and there is no way from outside to tell which
// button reads a grid. That makes it a thing to SAY, not a thing to veto: a warning keeps the finding
// (an incomplete recording still looks exactly like this) without stopping correct work.
@(private = "file")
interaction_note_empty_selection :: proc(
  session: ^Session,
  interaction: ^Interaction,
  step: Interaction_Step,
  control: Wnd_Node,
) {
  if step.scope == "" {
    return // nothing to scope the search to; not a dialog press
  }
  // A recording that picks a row in this window has already said what it means, so there is nothing
  // left to point out.
  for other in interaction.steps {
    if other.kind == .Select && other.scope == step.scope {
      return
    }
  }
  nodes, tree_ok := wnd_require_tree(session)
  if !tree_ok {
    return
  }
  window, found := interaction_resolve_scope(nodes, step.scope)
  if !found {
    return // resolved earlier; nothing more to say here
  }
  grid, empty := wnd_empty_selection_under(session, nodes, window)
  if !empty {
    return
  }
  fmt.eprintfln("  note: nothing is picked in '%s' (%s id=%d has no rows, no focus item,", step.scope, grid.class, grid.id)
  fmt.eprintfln("  m_nCurSelect -1) and #%d is about to be pressed.", control.id)
  fmt.eprintln("  Harmless if this window answers out of its own state - the dust dialog does. But if a")
  fmt.eprintln("  recording LOST its `select` step, this is what that looks like from here.")
}

// The NPC mover menu - wnd_find_mover_menu and nothing else.
//
// This USED to be a local "first id 10 at depth 2 wins", which is only the candidate filter and not the
// answer: a live tree holds several menus, and the one this picked was owned by a window implementing
// neither notify channel, so the very first step of a replay refused. The tie-break on the owner being
// the World window is the part that matters, and there is exactly one place that knows it.
@(private = "file")
interaction_mover_menu :: proc(session: ^Session) -> (menu: Wnd_Node, ok: bool) {
  nodes, tree_ok := wnd_require_tree(session)
  if !tree_ok {
    return
  }
  return wnd_find_mover_menu(nodes)
}

// The window a recorded scope names: EXACT whole title, at any depth.
//
// It used to require depth <= 1, matching a recorder that scoped everything to the outermost window.
// Both halves were wrong together: this server opens "Quicksell" as a CHILD of the shop, so the dialog
// a step actually belongs to is not top-level at all (see wnd_owning_window).
//
// Deliberately not wnd_resolve, which is the interactive spelling: a case-insensitive substring over
// the WHOLE tree. That is right for something you type and wrong for something replayed, and the live
// run proved it - "Fast Weapon Dust" matched both the dialog and the menu entry button that opens it,
// so a replay refused on an ambiguity that only existed because the search was too generous.
@(private = "file")
interaction_resolve_scope :: proc(nodes: []Wnd_Node, title: string) -> (node: Wnd_Node, ok: bool) {
  // Shallowest first, so a title that appears at two depths resolves to the outer one rather than to
  // whichever the walk happened to reach first.
  best_depth := max(int)
  for candidate in nodes {
    if candidate.title == title && candidate.depth < best_depth {
      node, ok, best_depth = candidate, true, candidate.depth
    }
  }
  if ok {
    return
  }
  // Case-insensitively, for a client that re-cases a title between builds. Still whole-title.
  for candidate in nodes {
    if strings.equal_fold(candidate.title, title) && candidate.depth < best_depth {
      node, ok, best_depth = candidate, true, candidate.depth
    }
  }
  return
}

// A control by id, inside the window the recording scoped it to. The scope is what makes an id
// unambiguous - ids repeat between windows - so a missing scope window is a hard failure and says so.
@(private = "file")
interaction_resolve_control :: proc(session: ^Session, step: Interaction_Step) -> (node: Wnd_Node, ok: bool) {
  nodes, tree_ok := wnd_require_tree(session)
  if !tree_ok {
    return
  }
  candidates := nodes
  if step.scope != "" {
    scope_node, found := interaction_resolve_scope(nodes, step.scope)
    if !found {
      fmt.eprintfln("  the window '%s' is not open, so #%d cannot be addressed.", step.scope, step.id)
      return
    }
    candidates = wnd_scope(nodes, scope_node)
  }
  matches := 0
  for candidate in candidates {
    if candidate.id == step.id {
      node = candidate
      matches += 1
    }
  }
  if matches == 0 {
    fmt.eprintfln("  no control with id %d%s.", step.id, step.scope == "" ? "" : fmt.tprintf(" in '%s'", step.scope))
    return
  }
  if matches > 1 {
    fmt.eprintfln("  id %d matches %d controls in '%s' - the recording is ambiguous.", step.id, matches, step.scope)
    return
  }
  return node, true
}

// The write-then-notify pair, shared with `wnd select` in spirit but reduced to what a replay needs:
// no --at escape hatch, no combo commentary, and every refusal already explained by the recorder's own
// output. See the WND_LISTBOX_* block in window.odin for why the offsets are searched for.
@(private = "file")
interaction_select :: proc(session: ^Session, node: Wnd_Node, row: int, at_offset: i64 = 0) -> bool {
  // An explicit offset short-circuits every search: the author has already answered the question the
  // search exists to ask. Unchecked by design - see Interaction_Step.at_offset for why a recording has
  // to be able to say this at all.
  if at_offset != 0 {
    if !write_u32_at(session.proc_info.handle, node.address + uintptr(at_offset), u32(row)) {
      fmt.eprintfln("  the row write to +0x%X failed.", at_offset)
      return false
    }
    // The notify still goes out: a parent that DOES handle the control's id gets its chance, and one
    // that does not (CWndLogin ignores the login list's 559 entirely) is unaffected either way.
    return remote_wnd_notify(session, node.parent, WNM_SELCHANGE, node.id, node.address, "npc interaction")
  }
  // An item grid first, because its answer is "call the client's own handler" rather than "write two
  // fields", and it is the shape the real NPC dialogs actually use.
  //
  // UNLESS RTTI SAYS LIST BOX. Both readers are structural searches over the same object and both can
  // match one control - the Forsaken Tower floor list matched each of them, and the grid path won here
  // purely by being first. See the longer note in cli_wnd_select: it clicks at a point derived from a
  // 10-wide icon grid, and reads a dword that is not the selection (it reported 1 where the field the
  // client actually reads held -1). Keep the two in step - this is the path `wnd play` uses, and the CLI
  // is the one people diagnose with, so a fix in only one of them is a fix you cannot reproduce.
  if node.class != "CWndListBox" {
    if _, is_grid := wnd_item_selection(session, node.address); is_grid {
      return wnd_item_select_row(session, node, row)
    }
  }
  view, indirect, located := wnd_selection_target(session, node)
  if !located {
    fmt.eprintfln("  no list of rows in id %d - it does not keep a selection the way CWndListBox does.", node.id)
    return false
  }
  _ = indirect
  if row >= len(view.items) {
    fmt.eprintfln("  row %d is out of range - the list holds %d row(s) right now.", row, len(view.items))
    return false
  }
  handle := session.proc_info.handle
  if !write_u32_at(handle, view.data_at + WND_LISTBOX_FOCUS_DELTA, u32(view.items[row])) {
    fmt.eprintln("  the m_pFocusItem write failed.")
    return false
  }
  if !write_u32_at(handle, view.data_at + WND_LISTBOX_SELECT_DELTA, u32(row)) {
    fmt.eprintln("  the m_nCurSelect write failed.")
    return false
  }
  return remote_wnd_notify(session, node.parent, WNM_SELCHANGE, node.id, view.items[row], "npc interaction")
}

// Has the thing this step is waiting for happened? Pure: the caller owns the clock.
interaction_wait_satisfied :: proc(session: ^Session, step: Interaction_Step) -> bool {
  // The same top-level exact match the control resolver uses. A wait that answered to any node in the
  // tree would be satisfied by the menu ENTRY that opens the dialog, not by the dialog.
  node, found := interaction_resolve_scope(wnd_tree(session), step.scope)
  visible := found && node.on_screen
  switch step.wait {
  case .Open:
    return found
  case .Close:
    return !found
  case .Show:
    return found && visible
  case .Hide:
    return !found || !visible
  }
  return false
}

// ============================================================================
// The run-scoped cache
// ============================================================================
//
// npc_run's poll needs the steps on every behaviour tick, and a tick must not read a file. So an
// interaction is loaded once and kept for the rest of the run.
//
// Keyed by NAME rather than held in a single slot, because a higher-priority rule can preempt one
// npc_run with another: one slot would hand the suspended step the wrong interaction when it resumed.
// Dropped when a run ends, so re-recording an interaction takes effect on the next run rather than
// needing memscan restarted.

interaction_cached :: proc(session: ^Session, name: string) -> (^Interaction, bool) {
  if name == "" {
    return nil, false
  }
  if existing, seen := &session.interaction_cache[name]; seen {
    return existing, true
  }
  loaded, ok := interaction_load(name)
  if !ok {
    return nil, false
  }
  session.interaction_cache[strings.clone(name)] = loaded
  entry, found := &session.interaction_cache[name]
  return entry, found
}

interaction_cache_reset :: proc(session: ^Session) {
  for key in session.interaction_cache {
    if entry, found := &session.interaction_cache[key]; found {
      interaction_free(entry)
    }
  }
  // The keys are our own clones, and are freed only after every value has been, so nothing is looked
  // up through a key that has already gone away.
  for key in session.interaction_cache {
    delete(key)
  }
  clear(&session.interaction_cache)
}

// ============================================================================
// Self-test
// ============================================================================
//
// The parser is the one part of this feature that can be tested with no game attached, and it is also
// the part a hand-edited file meets first. So it gets the same treatment the route cursor does: build a
// value in code, write it, read it back, and check the two agree - plus the malformed cases, because
// "refuses a bad file loudly" is a behaviour and not an accident.

interaction_selftest :: proc() {
  fmt.println("  --- npc interactions ---")
  fails := 0

  // 1. Round trip. Every step kind, every optional field both set and empty, because the writer skips
  //    what is empty and the reader has to cope with the gap.
  {
    original: Interaction
    original.desc = "Fast weapon dust"
    original.focus = "Dust Merchant"
    original.steps = make([dynamic]Interaction_Step)
    append(&original.steps, Interaction_Step{kind = .Menu, id = 192, label = "Fast weapon dust"})
    append(&original.steps, Interaction_Step{kind = .Wait_Window, wait = .Open, scope = "Fast Weapon Dust"})
    append(&original.steps, Interaction_Step{kind = .Select, id = 327, row = 2, scope = "Fast Weapon Dust"})
    append(&original.steps, Interaction_Step{kind = .Check, id = 534, on = true, scope = "Quicksell", label = "Blue Weapon"})
    append(&original.steps, Interaction_Step{kind = .Check, id = 699, on = false}) // off, and no scope
    append(&original.steps, Interaction_Step{kind = .Press, id = 1334, scope = "Fast Weapon Dust", label = "Button"})
    append(&original.steps, Interaction_Step{kind = .Press, id = 7}) // no scope, no label
    append(&original.steps, Interaction_Step{kind = .Close, scope = "Shop"})
    append(&original.steps, Interaction_Step{kind = .Wait_Time, seconds = 1.5})
    append(&original.steps, Interaction_Step{kind = .Wait_Window, wait = .Close, scope = "Fast Weapon Dust"})
    defer delete(original.steps)

    b := strings.builder_make(context.temp_allocator)
    interaction_serialize(&original, &b)
    text := strings.to_string(b)

    parsed, ok := interaction_deserialize("selftest", text)
    if !ok {
      fmt.eprintln("  FAIL: a file this very code wrote did not parse:")
      fmt.eprintln(text)
      fails += 1
    } else {
      defer interaction_free(&parsed)
      if parsed.desc != original.desc {
        fmt.eprintfln("  FAIL: desc round trip: got '%s', wanted '%s'", parsed.desc, original.desc)
        fails += 1
      }
      if parsed.focus != original.focus {
        fmt.eprintfln("  FAIL: focus round trip: got '%s', wanted '%s'", parsed.focus, original.focus)
        fails += 1
      }
      if len(parsed.steps) != len(original.steps) {
        fmt.eprintfln("  FAIL: step count: got %d, wanted %d", len(parsed.steps), len(original.steps))
        fmt.eprintln(text)
        fails += 1
      } else {
        for want, i in original.steps {
          got := parsed.steps[i]
          same :=
            got.kind == want.kind &&
            got.id == want.id &&
            got.scope == want.scope &&
            got.wait == want.wait &&
            got.seconds == want.seconds
          // row is only meaningful for Select; the parser leaves it -1 elsewhere, which the writer
          // never emits, so comparing it everywhere would be comparing an unwritten field.
          if want.kind == .Select && got.row != want.row {
            same = false
          }
          // Same reasoning for `on`: only Check writes it, and OFF must survive as OFF rather than
          // reading back as the zero value by accident - which is the one bug a bool field invites.
          if want.kind == .Check && got.on != want.on {
            same = false
          }
          if !same {
            fmt.eprintfln("  FAIL: step %d round trip: got %v, wanted %v", i + 1, got, want)
            fails += 1
          }
        }
      }
      // The label is a comment, so it must NOT survive as an argument - but it must not break the
      // parse either. That is the whole contract, and this is the half a reader could get wrong.
      if len(parsed.steps) > 0 && parsed.steps[0].id != 192 {
        fmt.eprintfln("  FAIL: a trailing comment ate the argument: id came back %d", parsed.steps[0].id)
        fails += 1
      }
    }
  }

  // 2. The refusals. Each of these is a file a person could plausibly hand-write, and every one of them
  //    has to fail rather than silently produce a half-interaction that misfires against a live client.
  refused := 0
  {
    bad := [?]struct {
      why:  string,
      text: string,
    } {
      {"no version line", "menu 192\n"},
      {"a version from the future", "version 99\nmenu 192\n"},
      {"a menu with no id", "version 1\nmenu\n"},
      {"a menu id that is not a number", "version 1\nmenu twelve\n"},
      {"a select with no row", "version 1\nselect #327 in 'Bag'\n"},
      // Not pedantry: a check with no state is the difference between "make sure it is on" and
      // "toggle it", and a tick-box that is already right would be turned OFF by the second reading.
      {"a check with no on/off", "version 1\ncheck #534 in 'Quicksell'\n"},
      {"a close with no window", "version 1\nclose\n"},
      {"a wait on nothing", "version 1\nwait open\n"},
      {"a wait that is neither a state nor a time", "version 1\nwait sideways 'Bag'\n"},
      {"a directive that does not exist", "version 1\nfrobnicate 3\n"},
    }
    refused = len(bad)
    for one in bad {
      parsed, ok := interaction_deserialize("selftest", one.text, true)
      if ok {
        fmt.eprintfln("  FAIL: %s was accepted", one.why)
        interaction_free(&parsed)
        fails += 1
      }
    }
  }

  // 3. Quoting. A window title with spaces is the normal case, not the exotic one - "Fast Weapon Dust"
  //    is three words - so the round trip through single quotes is load-bearing.
  {
    text := "version 1\nwait open 'Fast Weapon Dust'\npress #1 in 'Fast Weapon Dust'\n"
    parsed, ok := interaction_deserialize("selftest", text, true)
    if !ok {
      fmt.eprintln("  FAIL: a quoted multi-word title did not parse")
      fails += 1
    } else {
      defer interaction_free(&parsed)
      if len(parsed.steps) != 2 || parsed.steps[0].scope != "Fast Weapon Dust" || parsed.steps[1].scope != "Fast Weapon Dust" {
        fmt.eprintfln("  FAIL: quoted title round trip: %v", parsed.steps)
        fails += 1
      }
    }
  }

  // 4. The chart side. npc_run's arguments are round-tripped automatically by script_selftest_payload
  //    (it walks ACTIONS), so what is left to prove is the LINT rule that is new here: naming an
  //    interaction that is not on disk has to be a warning rather than silence. A chart is allowed to
  //    be written before its interaction is recorded, so this must not be an error - but a typo that
  //    is never mentioned is the failure this exists to prevent.
  {
    builder := rules_builder_begin()
    rule_row(builder, "Talk to somebody who is not there", all(always()))
    rule_step(builder, do_npc_run("zz_no_such_interaction_exists"))

    doc: Behaviour_Doc
    // CLONED: behaviour_doc_free deletes this, and a literal cannot be freed.
    doc.name = strings.clone("zz_selftest_npc")
    doc.rules = rules_builder_end(builder)
    defer behaviour_doc_free(&doc)

    warned := false
    for problem in script_lint(&doc) {
      if problem.level == .Warning && strings.contains(problem.text, "zz_no_such_interaction_exists") {
        warned = true
      }
      if problem.level == .Error {
        fmt.eprintfln("  FAIL: a missing interaction is an ERROR, not a warning: %s", problem.text)
        fails += 1
      }
    }
    if !warned {
      fmt.eprintln("  FAIL: naming an interaction that is not saved produced no warning")
      fails += 1
    }
  }

  if fails == 0 {
    fmt.printfln(
      "  PASS: every step kind round-trips with its optional fields set and unset (a check keeps ON as " +
      "ON and OFF as OFF), a '#1334' id is not eaten as a comment, multi-word titles survive quoting, " +
      "%d malformed files are all refused, and npc_run warns (never errors) on an interaction that is " +
      "not saved",
      refused,
    )
  } else {
    fmt.eprintfln("  FAIL: npc interactions: %d failure(s)", fails)
  }
}

// ============================================================================
// Commands
// ============================================================================

cli_wnd_record :: proc(session: ^Session, args: []string) {
  seconds := 20
  dry := false
  name: string
  for arg in args {
    switch {
    case arg == "--dry":
      dry = true
    case:
      if v, ok := strconv.parse_int(arg); ok && v > 0 {
        seconds = v
      } else if name == "" {
        name = strings.trim(arg, "'\"")
      }
    }
  }
  if name == "" && !dry {
    fmt.eprintln("usage: wnd record <name> [secs] [--dry]")
    fmt.eprintln("  --dry prints the interaction instead of saving it.")
    return
  }
  if name != "" && !bhv_name_ok(name) {
    fmt.eprintfln("wnd record: '%s' is not a usable name - %s.", name, BHV_NAME_RULE)
    return
  }
  // OWNED from here on. The watch loop resets the temp arena on every 30ms tick, and the argument this
  // came from lives there - so a name read after the recording would be reading freed bytes.
  owned_name := strings.clone(name)
  defer delete(owned_name)

  // Before the banner, not after: a recording that cannot start should say so instead of counting down
  // twenty seconds at somebody who is doing the interaction for nothing.
  if _, tree_ok := wnd_require_tree(session); !tree_ok {
    return
  }

  interaction: Interaction
  interaction.steps = make([dynamic]Interaction_Step)
  defer interaction_free(&interaction)

  // Seed the advisory focus line from what is selected RIGHT NOW, not only from the click on the NPC:
  // targeting it before starting the recording is the more natural order, and that click then never
  // happens during the capture. A world click still fills this in if it is still blank by then.
  if focus_name, known := interaction_focus_name(session); known {
    interaction.focus = strings.clone(focus_name)
  }

  recorder := Recorder {
    interaction = &interaction,
    session     = session,
    echo        = true,
  }
  fmt.printfln("wnd record: %ds. Do the interaction now - pushes become steps, window changes become waits.", seconds)
  ticks, watched := wnd_watch_run(session, seconds, record_event, &recorder)
  if !watched {
    return
  }
  wnd_watch_report_fidelity(ticks, seconds)
  if len(interaction.steps) == 0 {
    fmt.println("wnd record: nothing was captured. Did anything actually get clicked?")
    fmt.println("  `wnd watch` shows the raw transitions if you want to see what the poll sees.")
    return
  }
  // A recording that ends on a wait it will never satisfy is a recording that always times out. The
  // last step is dropped when it is a wait, because the interaction is over by then either way.
  for len(interaction.steps) > 0 {
    last := interaction.steps[len(interaction.steps) - 1]
    if last.kind != .Wait_Window && last.kind != .Wait_Time {
      break
    }
    // Keep a trailing close: "the dialog went away" is the honest end of an interaction, and waiting
    // for it is what stops the next step of a chart running while the UI is still up.
    if last.kind == .Wait_Window && (last.wait == .Close || last.wait == .Hide) {
      break
    }
    delete(last.scope)
    delete(last.label)
    pop(&interaction.steps)
  }
  recorder_drop_bystander_waits(&interaction)

  b := strings.builder_make(context.temp_allocator)
  interaction_serialize(&interaction, &b)
  if dry {
    fmt.println("--- would write ---")
    fmt.print(strings.to_string(b))
    return
  }
  if !interaction_save(&interaction, owned_name) {
    return
  }
  fmt.printfln("wnd record: %d step(s) -> %s", len(interaction.steps), interaction_file_path(owned_name))
  fmt.printfln(
    "  `wnd show %s` to read it back, `wnd play %s --dry` to check it against the live UI.",
    owned_name,
    owned_name,
  )
}

cli_wnd_play :: proc(session: ^Session, args: []string) {
  dry := false
  timeout := INTERACTION_WAIT_DEFAULT
  name: string
  i := 0
  for i < len(args) {
    switch {
    case args[i] == "--dry":
      dry = true
    case args[i] == "--timeout" && i + 1 < len(args):
      i += 1
      if v, ok := strconv.parse_f64(args[i]); ok && v > 0 {
        timeout = v
      }
    case:
      if name == "" {
        name = strings.trim(args[i], "'\"")
      }
    }
    i += 1
  }
  if name == "" {
    fmt.eprintln("usage: wnd play <name> [--dry] [--timeout <secs>]")
    return
  }
  interaction, ok := interaction_load(name)
  if !ok {
    return
  }
  defer interaction_free(&interaction)

  if _, tree_ok := wnd_require_tree(session); !tree_ok {
    return
  }
  // THE SELECTION GATE. A menu step hands the client a raw number that it uses as an index into the
  // selected NPC's own menu array, so answering the WRONG NPC is not a no-op - it is an out-of-bounds
  // read inside the client, which takes the game down rather than failing. The recorded focus name is
  // the only thing that can tell those apart, which is what makes it a gate rather than a note.
  if !dry && interaction.focus != "" {
    live, known := interaction_focus_name(session)
    if !known {
      fmt.eprintfln("wnd play: nothing is selected, and this was recorded against '%s'.", interaction.focus)
      fmt.eprintln("  Target it first - a menu answer is ignored while GetObjFocus() is NULL, and any")
      fmt.eprintln("  menu id is only meaningful for the NPC it was recorded on.")
      return
    }
    if !strings.equal_fold(live, interaction.focus) {
      fmt.eprintfln("wnd play: '%s' is selected, but this was recorded against '%s'.", live, interaction.focus)
      fmt.eprintln("  Refusing. Menu ids index the SELECTED NPC's own menu array (Character::m_abMoverMenu),")
      fmt.eprintln("  so replaying one against a different NPC reads out of bounds inside the client and")
      fmt.eprintln("  crashes the game. Target the right one, or re-record against this one.")
      return
    }
  }

  // interaction.name from here on, not `name`: a wait resets the temp arena between polls and the
  // argument lives there, so the name has to come from something the interaction owns.
  fmt.printfln("wnd play: %s (%d step%s)%s", interaction.name, len(interaction.steps),
    len(interaction.steps) == 1 ? "" : "s", dry ? "  [dry run - nothing is pressed]" : "")

  unchecked := 0
  for step, index in interaction.steps {
    fmt.printfln("[%d/%d] %s", index + 1, len(interaction.steps), interaction_step_line(step))
    if step.kind == .Wait_Window {
      if dry {
        // A dry run pressed nothing, so the thing this waits for is never going to happen and waiting
        // for it could only ever time out. Report the state as it stands and carry on: what a dry run
        // is worth checking is that every step RESOLVES, not that the client reacts.
        fmt.printfln("  would wait (right now it %s)",
          interaction_wait_satisfied(session, step) ? "already holds" : "does not hold")
        continue
      }
      if !interaction_wait_for(session, step, timeout) {
        fmt.eprintfln("wnd play: gave up after %.1fs waiting for '%s' to %s.",
          timeout, step.scope, INTERACTION_WAIT_NAMES[step.wait])
        fmt.eprintln("  The step before it may not have done what it did when this was recorded.")
        return
      }
      continue
    }
    if step.kind == .Wait_Time {
      if !dry {
        sync.mutex_unlock(&session.exec_mutex)
        time.sleep(time.Duration(step.seconds * f64(time.Second)))
        sync.mutex_lock(&session.exec_mutex)
      }
      continue
    }
    if !interaction_step_run(session, &interaction, step, dry) {
      if !dry {
        fmt.eprintfln("wnd play: stopped at step %d.", index + 1)
        return
      }
      // A dry run pressed nothing, so every window a press would have opened is shut and the controls
      // inside it cannot resolve. Stopping there would check almost nothing, so it carries on and
      // counts instead: what a dry run is worth is seeing the whole recording, and knowing which parts
      // could not be checked without actually doing it.
      unchecked += 1
    }
  }
  if dry && unchecked > 0 {
    fmt.printfln("wnd play: %s read to the end; %d step(s) could not be checked without pressing.", interaction.name, unchecked)
    return
  }
  fmt.printfln("wnd play: %s done.", interaction.name)
}

// Block until the wait holds or the timeout runs out. Releases exec_mutex between polls, the same way
// `wnd watch` and the radar do, so the watcher keeps ticking while a replay waits on the server.
@(private = "file")
interaction_wait_for :: proc(session: ^Session, step: Interaction_Step, timeout: f64) -> bool {
  deadline := time.Duration(timeout * f64(time.Second))
  start := time.tick_now()
  for {
    if interaction_wait_satisfied(session, step) {
      return true
    }
    if time.tick_since(start) >= deadline {
      return false
    }
    sync.mutex_unlock(&session.exec_mutex)
    time.sleep(INTERACTION_POLL_MS * time.Millisecond)
    sync.mutex_lock(&session.exec_mutex)
    free_all(context.temp_allocator)
  }
}

// One step as a line of prose, for the transport's progress output. Deliberately not the file syntax:
// this is what is happening, the file is what to replay.
interaction_step_line :: proc(step: Interaction_Step) -> string {
  label := step.label == "" ? "" : fmt.tprintf(" \"%s\"", step.label)
  switch step.kind {
  case .Menu:
    return fmt.tprintf("answer the NPC menu with id %d%s", step.id, label)
  case .Press:
    return fmt.tprintf("press #%d%s%s", step.id, step.scope == "" ? "" : fmt.tprintf(" in '%s'", step.scope), label)
  case .Select:
    return fmt.tprintf("select row %d of #%d%s", step.row, step.id,
      step.scope == "" ? "" : fmt.tprintf(" in '%s'", step.scope))
  case .Check:
    return fmt.tprintf("make sure #%d%s is %s%s", step.id,
      step.scope == "" ? "" : fmt.tprintf(" in '%s'", step.scope), step.on ? "ON" : "OFF", label)
  case .Close:
    return fmt.tprintf("make sure '%s' is closed", step.scope)
  case .Wait_Window:
    return fmt.tprintf("wait for '%s' to %s", step.scope, INTERACTION_WAIT_NAMES[step.wait])
  case .Wait_Time:
    return fmt.tprintf("wait %.1fs", step.seconds)
  }
  return "?"
}

cli_wnd_interactions :: proc() {
  names := interaction_list_names()
  if len(names) == 0 {
    fmt.printfln("no saved interactions (%s).", interaction_dir_path())
    fmt.println("  record one with `wnd record <name>`.")
    return
  }
  for name in names {
    interaction, ok := interaction_load(name, true)
    if !ok {
      fmt.printfln("  %-24s (unreadable)", name)
      continue
    }
    defer interaction_free(&interaction)
    fmt.printfln("  %-24s %d step%s%s", name, len(interaction.steps),
      len(interaction.steps) == 1 ? "" : "s", interaction.desc == "" ? "" : fmt.tprintf("  - %s", interaction.desc))
  }
  fmt.printfln("%d interaction(s).", len(names))
}

cli_wnd_show :: proc(args: []string) {
  if len(args) == 0 {
    fmt.eprintln("usage: wnd show <name>")
    return
  }
  name := strings.trim(args[0], "'\"")
  interaction, ok := interaction_load(name)
  if !ok {
    return
  }
  defer interaction_free(&interaction)
  fmt.printfln("%s  (%s)", name, interaction_file_path(name))
  if interaction.focus != "" {
    fmt.printfln("  recorded against '%s'", interaction.focus)
  }
  for step, index in interaction.steps {
    fmt.printfln("  %2d. %s", index + 1, interaction_step_line(step))
  }
}
