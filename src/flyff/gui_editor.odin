package flyff

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import rl "vendor:raylib"

import imgui "../../lib/odin-imgui"

// ===========================================================================
// The behaviour editor - the authoring surface for a rule list.
//
// THERE WAS A CANVAS HERE, and then there was a canvas editor's FURNITURE around a rule list. The
// canvas went with the graph (see script_rules.odin for the argument and BACKLOG.md for the corpus
// measurement that settled it); the furniture went in the redesign this file now holds. What the
// furniture cost, stated plainly because it is the thing not to rebuild: every rule printed its
// heading, a prose sentence, and then for every condition row and every step a label line, a
// full-width field and the catalog's help paragraph under it. Four rules did not fit on screen. Beside
// that sat a three-tab sidebar whose tabs were not siblings - a per-selection inspector, the
// document's own settings, and the linter.
//
// WHAT IT IS NOW. A stack of CARDS, one per rule, in priority order. A card's headline is the name you
// gave the rule; under it one line for the WHEN and one per step, each an icon plus the shortest true
// phrase script_prose.odin can produce. Everything longer is a tooltip. Clicking a card expands it IN
// PLACE into its editor - the inspector was deleted rather than moved, because a panel that edits
// whatever you last clicked is a second place to look for the row you are already looking at. The
// document's own facts (description, route, collision) live behind the gear, the linter behind its
// badge, and the run log along the bottom.
//
// WHAT IT EDITS. A Behaviour_Doc owned by Panel_State - never session.script. The running behaviour
// and the thing you are editing are separate on purpose: you can edit one while it runs, and
// re-running is what picks the edit up. There is no compile step at all; a rule's steps are a
// numbered list, so an insert moves nothing that anything else points at.
//
// THE ONE THING THAT LOOKS LIKE A RULE BREAK. gui.odin's contract is that the draw phase never
// touches `session` and issues every action as a CLI command. Saving here calls bhv_save directly.
// That is the same call `script export` makes and it touches no session state - the behaviours
// DIRECTORY is not session state, which is exactly why the browser already reads it from this phase
// (see the note atop gui_behaviour.odin). Anything that does reach the session - running the
// behaviour, arming it, stopping it - still goes through panel_enqueue. The rule is about the lock,
// and a file write is not under it.
// ===========================================================================

// Card metrics, authored at scale 1 and placed through px() like every other size in this UI.
CARD_PAD :: f32(10) // inside padding, all four sides
CARD_GAP :: f32(8) // between cards
CARD_ROUND :: f32(7)
CARD_BAR_W :: f32(4) // the left accent bar, tinted by the WHEN's category
CARD_INDENT :: f32(26) // the WHEN / DO lines hang under the headline by this much

Gui_Editor :: struct {
  open:       bool,
  doc:        Behaviour_Doc, // OWNED while open
  dirty:      bool,
  msg:        string, // owned - the last save / validation result
  msg_bad:    bool,
  msg_at:     f64, // rl.GetTime() when it was set, so it can fade
  name_buf:   [64]u8, // the SAVE TARGET; typing a new one here is a save-as, not a rename

  // TWO POSITIONS, and they are genuinely different questions. `open_rule` is which CARD is expanded -
  // one at a time, because two open cards is the wall of text this redesign exists to remove. `sel` is
  // what the Delete key would remove, and it may name a rule OR one of its steps (they share the
  // Node_Id space). Clicking a step inside an open card moves `sel` without closing the card, which is
  // why one field could not do both.
  open_rule:  Node_Id,
  sel:        Node_Id,
  selset:     [dynamic]Node_Id,

  // Undo. A ring of whole-document snapshots rather than a log of reversible edits: the document is
  // tens of rows, a deep copy is trivially cheap at this size, and "clone it before you touch it"
  // cannot get an inverse operation subtly wrong the way a per-edit undo log can.
  undo:       [dynamic]Behaviour_Doc,
  redo:       [dynamic]Behaviour_Doc,

  // The RULE's own label, and the behaviour's description - the two bits of chart-level prose. Seeded
  // when the open card or the document changes (rule_label_for / desc_buffer_for).
  rule_label_buffer:    [96]u8,
  rule_label_for:       Node_Id,
  desc_buffer:          [128]u8,
  desc_buffer_for:      string, // temp-allocated; compared by value, never freed

  // Which string field has its suggestion list open, as a hash of the field's ImGui id - one at a
  // time, across both panels. See the header of gui_fields.odin for why it is latched rather than
  // read live off IsItemActive.
  suggest_field:      u32,
  // What that field is currently offering, HELD rather than recomputed per frame. Half a mob corpus is
  // Gui_Frame.nearby_names, which the radar rebuilds from the live blips every frame - so a mob dying,
  // respawning or walking out of range reordered the list (or dropped a row) between the mouse going
  // down on a suggestion and coming back up, and a press ImGui cannot pair with the same id at the same
  // place is a click that never happened. Rebuilt only when something the USER changed says to: a
  // different field, different text typed, or a badge added or removed.
  suggest_rows:       [dynamic]string, // owned clones - the corpus they came from is temp-allocated
  suggest_for_query:  string, // owned
  suggest_for_badges: int,
  // Which Coord field is being typed as an @name rather than as numbers. Only needed while the
  // expression is still EMPTY - once there is text in it the data says so by itself.
  coord_expression_field: u32,


  // TEXT BUFFERS, one ED_TEXT_BUFFERS_PER_STEP-sized window per rule's WHEN and per step, in the list's
  // own reading order. Every string argument on screen needs a buffer of its own, and the whole list is
  // on screen - a collapsed card draws no fields, but the open one does and its slot has to be where
  // the indexing says it is, so the array covers every row either way.
  //
  // It is re-seeded from the document only when something OUTSIDE a field rewrote a row's strings
  // (undo, a block-kind swap, a row added or deleted), tracked by options_revision. Re-seeding every
  // frame would be simpler and wrong: overwriting the buffer under a live ImGui text field moves the
  // caret to the end on every keystroke. Editing writes straight back into the step, so between those
  // events the two are always in sync and there is nothing to re-seed.
  text_buffers:              [dynamic][ED_TEXT_BUFFER_SIZE]u8,
  options_revision:          int,
  options_seeded_revision:   int, // the options_revision the buffers hold; starts equal, so 0 means "seed me"
  options_seeded_step_count: int, // window count they were seeded from

  // One-shot popup requests. Set from somewhere that is not where the popup lives - the browser's
  // Configure... entry, the toolbar badge - and consumed by the frame that opens it. A popup's id comes
  // off the current window's id stack, so OpenPopup has to run in the same window as BeginPopup; a
  // boolean is how the request crosses that.
  settings_open: bool,
  problems_open: bool,

  // The linter's output is deliberately NOT cached here. editor_window lints once per frame into temp
  // and passes the slice down to the two things that read it - the header badge and the popup. A cached
  // list would need invalidating on every edit path, and one missed path is a panel confidently
  // reporting problems the behaviour no longer has, which is worse than having no panel.
  show_notes:   bool, // notes are legitimate and numerous - hidden until asked for
  trace_open:   bool,
  trace_follow: bool, // stick to the newest row
  trace_share:  f32,  // the run log's share of the height, dragged by the splitter

  // The row a click in the run log or the Problems popup asked to be shown. Consumed by the card list
  // on the next frame - a request rather than a scroll position, because the list is rebuilt each frame.
  scroll_to: Node_Id,
}

// ===========================================================================
// Lifetime
// ===========================================================================

gui_editor_free :: proc(ed: ^Gui_Editor) {
  if ed.doc.name != "" || ed.doc.rules != nil {
    behaviour_doc_free(&ed.doc)
  }
  ed_history_clear(ed)
  ed_suggest_rows_clear(ed)
  delete(ed.suggest_rows)
  delete(ed.undo)
  delete(ed.redo)
  delete(ed.selset)
  delete(ed.text_buffers)
  delete(ed.msg)
  ed^ = {}
}

// ===========================================================================
// Undo / redo
// ===========================================================================

ED_UNDO_MAX :: 32

@(private = "file")
ed_history_clear :: proc(ed: ^Gui_Editor) {
  for &d in ed.undo {
    behaviour_doc_free(&d)
  }
  clear(&ed.undo)
  for &d in ed.redo {
    behaviour_doc_free(&d)
  }
  clear(&ed.redo)
}

// Call BEFORE mutating. Every edit path goes through here, which is why the rule is stated as
// "snapshot, then edit" rather than left to each site to remember an inverse. (Not file-private: the
// badge field in gui_fields.odin is an edit path too, and one that adds and removes whole values.)
ed_snapshot :: proc(ed: ^Gui_Editor) {
  append(&ed.undo, behaviour_doc_clone(ed.doc))
  if len(ed.undo) > ED_UNDO_MAX {
    behaviour_doc_free(&ed.undo[0])
    ordered_remove(&ed.undo, 0)
  }
  // A new edit invalidates the redo branch - the future you could have gone back to no longer follows
  // from the present.
  for &d in ed.redo {
    behaviour_doc_free(&d)
  }
  clear(&ed.redo)
}

@(private = "file")
ed_undo :: proc(ed: ^Gui_Editor) {
  if len(ed.undo) == 0 {
    return
  }
  append(&ed.redo, ed.doc)
  ed.doc = pop(&ed.undo)
  ed_after_history(ed)
}

@(private = "file")
ed_redo :: proc(ed: ^Gui_Editor) {
  if len(ed.redo) == 0 {
    return
  }
  append(&ed.undo, ed.doc)
  ed.doc = pop(&ed.redo)
  ed_after_history(ed)
}

// The document was swapped wholesale, so anything that POINTS INTO it has to be re-derived: the text
// buffers, and any selection or open card naming a row this version does not have.
@(private = "file")
ed_after_history :: proc(ed: ^Gui_Editor) {
  ed.dirty = true
  ed.options_revision += 1
  alive :: proc(ed: ^Gui_Editor, id: Node_Id) -> bool {
    return ed_step(ed, id) != nil || ed_rule(ed, id) != nil
  }
  if ed_rule(ed, ed.open_rule) == nil {
    ed.open_rule = 0
  }
  if !alive(ed, ed.sel) {
    ed.sel = 0
  }
  for i := len(ed.selset) - 1; i >= 0; i -= 1 {
    if !alive(ed, ed.selset[i]) {
      ordered_remove(&ed.selset, i)
    }
  }
}

// ===========================================================================
// Selection
// ===========================================================================

@(private = "file")
ed_sel_only :: proc(ed: ^Gui_Editor, id: Node_Id) {
  clear(&ed.selset)
  ed.sel = id
  if id != 0 {
    append(&ed.selset, id)
  }
}

// Expand <id>'s card, selecting the rule with it. Passing the card that is already open CLOSES it, so
// the headline is one control with two states rather than a chevron beside it that does the same thing.
@(private = "file")
ed_open_card :: proc(ed: ^Gui_Editor, id: Node_Id) {
  if ed.open_rule == id {
    ed.open_rule = 0
    ed_sel_only(ed, 0)
    return
  }
  ed.open_rule = id
  ed_sel_only(ed, id)
}

@(private = "file")
ed_msg :: proc(ed: ^Gui_Editor, text: string, bad: bool) {
  delete(ed.msg)
  ed.msg = strings.clone(text)
  ed.msg_bad = bad
  ed.msg_at = rl.GetTime()
}

// Open an existing behaviour. bhv_open resolves a saved file, so this is the same "which behaviour is
// this name" answer the browser and `script run` give.
// `options` opens straight into the behaviour SETTINGS popup. That is the browser's Configure... entry:
// changing which route a behaviour walks should not require reading its rules first.
gui_editor_open :: proc(ps: ^Panel_State, name: string, options := false) {
  ed := &ps.ed
  gui_editor_free(ed)
  doc, ok := bhv_open(name)
  if !ok {
    // The file went away between the directory scan and the click. Go back to the browser rather
    // than leaving the user on a bare map with no window and no explanation.
    ps.browser_open = true
    ps.browser_rescan = true
    return
  }
  ed.doc = doc
  ed_begin(ed, name)
  ed.settings_open = options
}

// A blank behaviour. It exists only in memory until Save - there is no empty file to clean up if the
// user changes their mind, and an empty behaviour could not be run anyway.
//
// It starts with ONE RULE rather than nothing. An empty list has no affordance on it that says what a
// behaviour is made of, and the first row - `WHEN always DO (nothing yet)` - is the shape of the whole
// language, so the editor opens on an example of itself.
gui_editor_new :: proc(ps: ^Panel_State) {
  ed := &ps.ed
  gui_editor_free(ed)
  name := ed_free_name()
  ed.doc = Behaviour_Doc {
    name  = strings.clone(name),
    rules = make([dynamic]Rule),
  }
  ed_begin(ed, name)
  // Opened, not merely added: the first card is the whole language in one screen, and it says more
  // expanded - a WHEN you can change and an empty DO asking to be filled - than a collapsed row would.
  ed_open_card(ed, ed_add_rule(ed, snapshot = false))
  ed.dirty = false // the seeded rule is the empty state, not an edit to be warned about on close
  ed_msg(ed, "new behaviour - set the rule's WHEN, then add what it should DO", false)
}

@(private = "file")
ed_begin :: proc(ed: ^Gui_Editor, name: string) {
  ed.open = true
  panel_buf_set(ed.name_buf[:], name)
  ed_history_clear(ed) // a different behaviour: undoing into the previous one would be nonsense
  clear(&ed.selset)
  ed.sel = 0
  ed.open_rule = 0
  ed.trace_share = ED_TRACE_SHARE_DEFAULT
}

gui_editor_close :: proc(ps: ^Panel_State) {
  gui_editor_free(&ps.ed)
  ps.browser_open = true // back where you came from
  ps.browser_rescan = true
}

// First unused chartN. Checks BOTH namespaces: a name that matches an Odin behaviour would silently
// shadow it the moment it was saved, which is not what "new" should ever mean.
@(private = "file")
ed_free_name :: proc() -> string {
  for i in 1 ..< 1000 {
    n := fmt.tprintf("chart%d", i)
    if !bhv_exists(n) && behaviour_def(n) == nil {
      return n
    }
  }
  return "chart"
}

// ===========================================================================
// Model edits
//
// Every edit is "snapshot, then mutate" - ed_snapshot clones the whole document into the undo ring
// before anything moves. That is the rule rather than an inverse-operation per edit, because a
// document is tens of rows and a deep copy at this size costs nothing next to getting an inverse
// subtly wrong.
//
// THERE IS NOTHING TO RE-RESOLVE ANY MORE. Every edit used to end in ed_touch, which re-derived the
// jump indices from the node identities - the editor's entire compile step, and one that could not be
// skipped without producing a program that jumped to where a node used to be. A rule's steps are a
// numbered list, so an insert or a delete moves nothing that anything else points at.
// ===========================================================================

@(private = "file")
ed_touch :: proc(ed: ^Gui_Editor) {
  ed.dirty = true
  ed.options_revision += 1
}

// The rule <id> names, or nil. A rule and a step share the Node_Id space, so the two finders are
// separate lookups over the same numbers rather than one that returns a union.
@(private = "file")
ed_rule :: proc(ed: ^Gui_Editor, id: Node_Id) -> ^Rule {
  if id == 0 {
    return nil
  }
  for &r in ed.doc.rules {
    if r.id == id {
      return &r
    }
  }
  return nil
}

@(private = "file")
ed_rule_index :: proc(ed: ^Gui_Editor, id: Node_Id) -> int {
  for r, i in ed.doc.rules {
    if r.id == id {
      return i
    }
  }
  return -1
}

@(private = "file")
ed_step :: proc(ed: ^Gui_Editor, id: Node_Id) -> ^Script_Step {
  if id == 0 {
    return nil
  }
  for &r in ed.doc.rules {
    for &s in r.steps {
      if s.id == id {
        return &s
      }
    }
  }
  return nil
}

// Which rule owns step <id>, and where in its list it sits. Both, because every edit that acts on a
// step needs the owner too - deleting one, moving one, or inserting next to one.
@(private = "file")
ed_step_home :: proc(ed: ^Gui_Editor, id: Node_Id) -> (rule: int, index: int) {
  for r, ri in ed.doc.rules {
    for s, si in r.steps {
      if s.id == id {
        return ri, si
      }
    }
  }
  return -1, -1
}

// Next free id across BOTH namespaces. Rules and steps share it because everything downstream - the
// trace ring, the Problems tab, the editor's own selection - addresses rows by a single Node_Id and
// would otherwise have to carry which kind of thing each one was.
@(private = "file")
ed_next_id :: proc(ed: ^Gui_Editor) -> Node_Id {
  hi := Node_Id(0)
  for r in ed.doc.rules {
    hi = max(hi, r.id)
    for s in r.steps {
      hi = max(hi, s.id)
    }
  }
  return hi + 1
}

// Rebuild a step's one-line label from its parsed form. src is presentation only and regenerated,
// never edited - the same rule bhv_deserialize follows, so a label can never disagree with its block.
@(private = "file")
ed_relabel :: proc(s: ^Script_Step) {
  delete(s.src)
  s.src = step_label(s^)
}

// Fill a fresh payload the way an omitted optional argument would be filled. Strings are CLONED
// rather than left as literals: script_step_free deletes them, and freeing rodata corrupts the heap.
@(private = "file")
ed_defaults :: proc(spec: []Param_Spec, nums: ^[4]f64, strs: ^[2]string) {
  for p, i in spec {
    num_slot, str_slot := param_slots(spec, i)
    switch p.kind {
    case .Num, .Duration, .Percent:
      nums[num_slot] = p.optional ? p.def : 0
    case .Coord:
      nums[num_slot] = 0
      nums[num_slot + 1] = 0
      strs[str_slot] = strings.clone("")
    case .Str, .Names, .Mob, .Key, .Var_Name, .Choice, .Chart_Name, .Interaction_Name:
      strs[str_slot] = strings.clone("")
    }
  }
}

@(private = "file")
ed_set_action_kind :: proc(ed: ^Gui_Editor, s: ^Script_Step, kind: Script_Action_Kind, snapshot := true) {
  if snapshot {
    ed_snapshot(ed)
  }
  delete(s.action.strs[0])
  delete(s.action.strs[1])
  s.action = Script_Action {
    kind = kind,
  }
  if def := action_def(kind); def != nil {
    ed_defaults(def.params, &s.action.nums, &s.action.strs)
  }
  ed_relabel(s)
  ed_touch(ed) // bumps options_revision, which is what reseeds this row's text buffers
}

@(private = "file")
ed_set_event_kind :: proc(ed: ^Gui_Editor, s: ^Script_Step, ev: ^Script_Event, kind: Script_Event_Kind, snapshot := true) {
  if snapshot {
    ed_snapshot(ed)
  }
  negate := ev.negate
  delete(ev.strs[0])
  delete(ev.strs[1])
  ev^ = Script_Event {
    kind   = kind,
    negate = negate,
  }
  if def := event_def(kind); def != nil {
    ed_defaults(def.params, &ev.nums, &ev.strs)
  }
  // s is nil for a RULE's condition, which labels no step - see the same nilable parameter on
  // ed_params. Only a step has a caption to rebuild.
  if s != nil {
    ed_relabel(s)
  }
  ed_touch(ed)
}

// --- rules ------------------------------------------------------------------------------------------

// Add a rule, at the BOTTOM. Position is urgency in this model, so a new rule arriving at the top
// would silently outrank everything already there; the bottom is the one end where arriving changes
// nothing about what the existing rules do.
@(private = "file")
ed_add_rule :: proc(ed: ^Gui_Editor, snapshot := true) -> Node_Id {
  if snapshot {
    ed_snapshot(ed)
  }
  rule := Rule {
    id      = ed_next_id(ed),
    label   = strings.clone("New rule"),
    steps   = make([dynamic]Script_Step),
    enabled = true,
  }
  // Seeded with `always` rather than left blank. A rule with no condition is an ERROR the linter
  // reports immediately, and greeting a new row with a red badge is a worse introduction than a row
  // that works and needs narrowing.
  condition_row_ptr(&rule.condition, 0)^ = Script_Event{kind = .Always}
  rule.condition.row_count = 1
  append(&ed.doc.rules, rule)
  ed_touch(ed)
  return rule.id
}

@(private = "file")
ed_delete_rule :: proc(ed: ^Gui_Editor, id: Node_Id, snapshot := true) {
  index := ed_rule_index(ed, id)
  if index < 0 {
    return
  }
  if snapshot {
    ed_snapshot(ed)
  }
  rule_free(&ed.doc.rules[index])
  ordered_remove(&ed.doc.rules, index)
  if ed.sel == id {
    ed.sel = 0
  }
  if ed.open_rule == id {
    ed.open_rule = 0
  }
  ed_touch(ed)
}

// Move a rule up or down the list. This is the one edit that CHANGES BEHAVIOUR without touching a
// single value - position is urgency, so a rule moved above another now interrupts it.
@(private = "file")
ed_move_rule :: proc(ed: ^Gui_Editor, id: Node_Id, delta: int) {
  from := ed_rule_index(ed, id)
  if from < 0 {
    return
  }
  to := clamp(from + delta, 0, len(ed.doc.rules) - 1)
  if to == from {
    return
  }
  ed_snapshot(ed)
  moved := ed.doc.rules[from]
  ordered_remove(&ed.doc.rules, from)
  inject_at(&ed.doc.rules, to, moved)
  ed_touch(ed)
}

// --- steps ------------------------------------------------------------------------------------------

// Add a step to <rule_id>, after <after> when it names one of that rule's steps and at the end
// otherwise. Returns 0 when the rule is gone, which is what the palette checks before selecting the
// new row.
@(private = "file")
ed_add_step :: proc(ed: ^Gui_Editor, rule_id: Node_Id, op: Script_Op, snapshot := true, after: Node_Id = 0) -> Node_Id {
  index := ed_rule_index(ed, rule_id)
  if index < 0 {
    return 0
  }
  if snapshot {
    ed_snapshot(ed)
  }
  s := Script_Step {
    id = ed_next_id(ed),
    op = op,
  }
  s.src = step_label(s)
  rule := &ed.doc.rules[index]
  at := len(rule.steps)
  if after != 0 {
    for existing, i in rule.steps {
      if existing.id == after {
        at = i + 1
        break
      }
    }
  }
  inject_at(&rule.steps, at, s)
  ed_touch(ed)
  return s.id
}

@(private = "file")
ed_delete_step :: proc(ed: ^Gui_Editor, id: Node_Id, snapshot := true) {
  rule, index := ed_step_home(ed, id)
  if rule < 0 {
    return
  }
  if snapshot {
    ed_snapshot(ed)
  }
  script_step_free(&ed.doc.rules[rule].steps[index])
  ordered_remove(&ed.doc.rules[rule].steps, index)
  if ed.sel == id {
    ed.sel = 0
  }
  for v, i in ed.selset {
    if v == id {
      ordered_remove(&ed.selset, i)
      break
    }
  }
  ed_touch(ed)
}

// Move a step within its own rule. It cannot move BETWEEN rules: a step belongs to the condition that
// selects it, and a drag that quietly re-homed one would be the easiest way in this editor to change
// what a behaviour does without noticing.
@(private = "file")
ed_move_step :: proc(ed: ^Gui_Editor, id: Node_Id, delta: int) {
  rule, from := ed_step_home(ed, id)
  if rule < 0 {
    return
  }
  steps := &ed.doc.rules[rule].steps
  to := clamp(from + delta, 0, len(steps) - 1)
  if to == from {
    return
  }
  ed_snapshot(ed)
  moved := steps[from]
  ordered_remove(steps, from)
  inject_at(steps, to, moved)
  ed_touch(ed)
}

// Everything selected, in one undoable step - deleting three rows should cost one Ctrl+Z, not three.
@(private = "file")
ed_delete_selection :: proc(ed: ^Gui_Editor) {
  if len(ed.selset) == 0 {
    return
  }
  ed_snapshot(ed)
  ids := make([]Node_Id, len(ed.selset), context.temp_allocator)
  copy(ids, ed.selset[:])
  for id in ids {
    // A step and a rule share the id space, so which one this is decides which delete runs. Steps
    // first: deleting a rule takes its steps with it, and a selection can hold both.
    if _, index := ed_step_home(ed, id); index >= 0 {
      ed_delete_step(ed, id, snapshot = false)
    } else {
      ed_delete_rule(ed, id, snapshot = false)
    }
  }
  ed_sel_only(ed, 0)
}

// Drop a saved waypoint set into the OPEN behaviour: it becomes the ROUTE, plus a rule that patrols it
// if nothing already does.
//
// It used to paste one walk_to step per waypoint, wired in a chain. That is exactly the shape the
// redesign was aimed at - 123 of the old corpus's 322 nodes were a route wearing graph clothes - and a
// route has a better editor than any list could be, because you draw it on the map.
@(private = "file")
ed_import_waypoint_set :: proc(ed: ^Gui_Editor, set: Waypoint_Set) -> int {
  if len(set.waypoints) == 0 || set.name == "" {
    return 0
  }
  ed_snapshot(ed)
  delete(ed.doc.route)
  ed.doc.route = strings.clone(set.name)
  patrols := false
  for r in ed.doc.rules {
    for s in r.steps {
      if s.op == .Action && s.action.kind == .Patrol {
        patrols = true
      }
    }
  }
  if !patrols {
    id := ed_add_rule(ed, snapshot = false)
    if rule := ed_rule(ed, id); rule != nil {
      delete(rule.label)
      rule.label = strings.clone("Walk the route")
    }
    if step_id := ed_add_step(ed, id, .Action, snapshot = false); step_id != 0 {
      if step := ed_step(ed, step_id); step != nil {
        ed_set_action_kind(ed, step, .Patrol, snapshot = false)
      }
    }
  }
  ed_touch(ed)
  return len(set.waypoints)
}
// --- category colours and icons ------------------------------------------------------------------
//
// These outlived the canvas: a rule row is tinted by its block's category exactly as a node was.
// Colour was never a canvas idea - it says what a step is ABOUT, and a list needs that as much as a
// graph did.

// accent and the chart was a wall of identical blue boxes. The op is the poorer of the two signals
// here - it is already legible from the node's ports and its title - so colour now carries the block's
// CATEGORY, and the shape of control flow moved to the icon. Both survive a zoom-out that eats the text.
//
// Package-visible, not file-private: the browser tints a block's tile with .Sub too, and a second copy
// of that colour is how the tile and the node it becomes would drift apart.
ed_cat_color :: proc(cat: Block_Cat) -> imgui.Vec4 {
  switch cat {
  case .Flow:
    return imgui.Vec4{0.639, 0.522, 0.886, 1} // purple
  case .Sense:
    return imgui.Vec4{0.353, 0.780, 0.760, 1} // teal
  case .Target:
    return COL_WARN // amber
  case .Move:
    return COL_ACCENT // blue
  case .Combat:
    return imgui.Vec4{0.878, 0.400, 0.361, 1} // warm red, a shade off COL_BAD so a fail wire stays distinct
  case .Timing:
    return imgui.Vec4{0.520, 0.600, 0.700, 1} // slate
  case .Vars:
    return COL_OK // green
  case .System:
    return imgui.Vec4{0.941, 0.560, 0.220, 1} // orange
  case .Sub:
    return imgui.Vec4{0.925, 0.435, 0.729, 1} // magenta - the one hue no catalog category uses, so a
    // block you made yourself never reads as one that shipped with the tool
  }
  return COL_TEXT_DIM
}

// Package-visible for the same reason ed_cat_color is: a behaviour's tile in the browser is iconned by
// its top rule's category, and a second copy of that mapping is how the tile and the card it opens
// would drift apart.
ed_cat_icon :: proc(cat: Block_Cat) -> rune {
  switch cat {
  case .Flow:
    return ICON_CAT_FLOW
  case .Sense:
    return ICON_CAT_SENSE
  case .Target:
    return ICON_CAT_TARGET
  case .Move:
    return ICON_CAT_MOVE
  case .Combat:
    return ICON_CAT_COMBAT
  case .Timing:
    return ICON_CAT_TIMING
  case .Vars:
    return ICON_CAT_VARS
  case .System:
    return ICON_CAT_SYSTEM
  case .Sub:
    return ICON_CAT_SUB
  }
  return ICON_CAT_FLOW
}

@(private = "file")
ed_node_color :: proc(s: Script_Step) -> imgui.Vec4 {
  return ed_cat_color(block_cat(s))
}

@(private = "file")
ed_node_icon :: proc(s: Script_Step) -> rune {
  if s.op == .Wait_For {
    return ICON_CAT_TIMING
  }
  return ed_cat_icon(block_cat(s))
}

// ===========================================================================
// The window
//
// Two rows of header, then the rule list, then - when it is open - the run log along the bottom with a
// draggable splitter between them. There is no side panel: every one of the three things that used to
// be in one is either inside the card you expanded, or behind the control that names it.
// ===========================================================================

// The run log's share of the height when the strip is open, before anyone drags the splitter.
ED_TRACE_SHARE_DEFAULT :: f32(0.32)
ED_TRACE_SHARE_MIN :: f32(0.12)
ED_TRACE_SHARE_MAX :: f32(0.70)

editor_window :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  ed := &ps.ed
  vp := imgui.GetMainViewport()
  imgui.DrawList_AddRectFilled(
    imgui.GetBackgroundDrawList(),
    vp.Pos,
    {vp.Pos.x + vp.Size.x, vp.Pos.y + vp.Size.y},
    u32_of({0.02, 0.03, 0.04, 0.72}),
  )
  m := px(20)
  imgui.SetNextWindowPos({vp.Pos.x + m, vp.Pos.y + m}, .Always)
  imgui.SetNextWindowSize({vp.Size.x - 2 * m, vp.Size.y - 2 * m}, .Always)

  // ### keeps the window's identity stable while the visible title changes with the name and the
  // dirty marker - without it ImGui would treat every rename as a brand new window.
  title := fmt.ctprintf("%s%s###bhvedit", ed.doc.name == "" ? "(unnamed)" : ed.doc.name, ed.dirty ? "  *" : "")
  open := true
  if imgui.Begin(title, &open, {.NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoDocking}) {
    // ONCE per frame, into temp, and handed to both things that read it - the header badge and the
    // popup behind it. See the note on Gui_Editor.show_notes for why it is not cached on the struct.
    problems := script_lint(&ed.doc)
    editor_header(ps, ed, f, problems)
    editor_shortcuts(ed)

    // The list takes what is left; the log takes its share off the BOTTOM of that, and the splitter
    // between them moves the share. Explicit pixel heights rather than ImGui's negative-height form,
    // because the splitter has to know the track it is dragging along.
    avail := imgui.GetContentRegionAvail().y
    splitter_h := px(8)
    list_h, log_h := avail, f32(0)
    if ed.trace_open {
      share := clamp(ed.trace_share, ED_TRACE_SHARE_MIN, ED_TRACE_SHARE_MAX)
      log_h = math.round((avail - splitter_h) * share)
      list_h = avail - splitter_h - log_h
    }
    if imgui.BeginChild("##rules", {0, list_h}, {.Borders}) {
      editor_rule_list(ed, f)
    }
    imgui.EndChild()
    if ed.trace_open {
      editor_log_splitter(ed, splitter_h, avail - splitter_h)
      if imgui.BeginChild("##trace", {0, log_h}, {.Borders}) {
        gui_ed_trace(ps, ed, f)
      }
      imgui.EndChild()
    }
    // Both popups are opened from the header and drawn here, in the SAME window: a popup's id comes off
    // the current window's id stack, so an OpenPopup in one window and a BeginPopup in another silently
    // never appears (the same trap gui_fields.odin's header documents).
    editor_settings_popup(ed)
    editor_problems_popup(ed, problems)
  }
  imgui.End()
  if !open {
    gui_editor_close(ps)
    return
  }
}

// The drag handle between the rule list and the run log. An InvisibleButton IS the widget - it takes
// the mouse and draws nothing - and the grip line over it is drawn by hand so it can light on hover
// without a style push. `track` is the height the share is a fraction OF, so a drag moves the split by
// the distance the mouse actually travelled.
@(private = "file")
editor_log_splitter :: proc(ed: ^Gui_Editor, height, track: f32) {
  p := imgui.GetCursorScreenPos()
  w := imgui.GetContentRegionAvail().x
  imgui.InvisibleButton("##logsplit", {w, height})
  hot := imgui.IsItemHovered() || imgui.IsItemActive()
  if hot {
    imgui.SetMouseCursor(.ResizeNS)
  }
  if imgui.IsItemActive() && track > 1 {
    ed.trace_share = clamp(ed.trace_share - imgui.GetIO().MouseDelta.y / track, ED_TRACE_SHARE_MIN, ED_TRACE_SHARE_MAX)
  }
  // A short centred grip rather than a full-width rule: a line spanning the window reads as a border
  // between two panels, which is the one thing it must not look like - it is a control.
  y := math.round(p.y + height * 0.5)
  grip := min(px(80), w * 0.25)
  imgui.DrawList_AddLine(
    imgui.GetWindowDrawList(),
    {math.round(p.x + w * 0.5 - grip), y},
    {math.round(p.x + w * 0.5 + grip), y},
    u32_of(tint(COL_BORDER, hot ? 1.0 : 0.55)),
    px(2),
  )
}

// --- header ----------------------------------------------------------------------------------------

// How many DISTINCT blocks in the open behaviour cannot run right now, and the first reason.
// Deliberately NOT part of script_lint: the linter answers questions about the DOCUMENT, and "the game
// is not attached" is a fact about this minute that would make every behaviour light up with warnings
// the moment you closed the client. This is a toolbar readout instead, computed from the same
// Gui_Frame runnability snapshot the palette greys with.
@(private = "file")
ed_run_blockers :: proc(ed: ^Gui_Editor, f: ^Gui_Frame) -> (count: int, first_why: string) {
  seen_actions: bit_set[Script_Action_Kind]
  seen_events: bit_set[Script_Event_Kind]
  note_event :: proc(ev: Script_Event, f: ^Gui_Frame, seen: ^bit_set[Script_Event_Kind], count: ^int, first_why: ^string) {
    if ev.kind == .None || ev.kind in seen^ {
      return
    }
    seen^ += {ev.kind}
    if f.event_usable[ev.kind] {
      return
    }
    count^ += 1
    if first_why^ == "" {
      first_why^ = f.event_why_not[ev.kind]
    }
  }
  note_condition :: proc(c: Script_Condition, f: ^Gui_Frame, seen: ^bit_set[Script_Event_Kind], count: ^int, first_why: ^string) {
    for i in 0 ..< condition_row_count(c) {
      note_event(condition_row(c, i), f, seen, count, first_why)
    }
  }
  for rule in ed.doc.rules {
    note_condition(rule.condition, f, &seen_events, &count, &first_why)
    for s in rule.steps {
      if s.action.kind != .None && s.action.kind not_in seen_actions {
        seen_actions += {s.action.kind}
        if !f.action_usable[s.action.kind] {
          count += 1
          if first_why == "" {
            first_why = f.action_why_not[s.action.kind]
          }
        }
      }
      note_condition(s.condition, f, &seen_events, &count, &first_why)
      if s.has_until {
        note_condition(s.until, f, &seen_events, &count, &first_why)
      }
    }
  }
  return
}

@(private = "file")
editor_header :: proc(ps: ^Panel_State, ed: ^Gui_Editor, f: ^Gui_Frame, problems: []Chart_Problem) {
  running := f.script_active && f.script_name == ed.doc.name

  imgui.SetNextItemWidth(px(190))
  imgui.InputTextWithHint("##edname", "behaviour name", cstring(raw_data(ed.name_buf[:])), len(ed.name_buf))
  name := strings.trim_space(panel_buf_str(ed.name_buf[:]))
  if imgui.IsItemHovered() {
    imgui.SetTooltip("The file this saves to. Typing a different name here is a SAVE AS - use the browser's Rename to rename.")
  }

  // THE MODE COMBO IS GONE, and so is the "watchers only" badge beside it. A rule list always loops -
  // "read the list every tick" has no end condition - and every list is armable, so neither question
  // has two answers to pick between any more.

  // What the BEHAVIOUR is, rather than what it does: description, route, collision. One button, because
  // three settings that belong to the document and to no rule in particular do not earn a permanent
  // panel next to the rules they are not part of.
  imgui.SameLine(0, px(12))
  if gui_icon_button("edsettings", ICON_SETTINGS, false, "Behaviour settings - description, route, collision") {
    imgui.OpenPopup("##edsettings")
  }

  imgui.SameLine(0, px(6))
  can_save := bhv_name_ok(name) && len(ed.doc.rules) > 0
  if !can_save {
    imgui.BeginDisabled()
  }
  if gui_icon_button("edsave", ICON_SAVE, ed.dirty, ed.dirty ? "Save (unsaved changes)" : "Save", ed.dirty ? COL_WARN : COL_OK) {
    ed_save(ps, ed)
  }
  if !can_save {
    imgui.EndDisabled()
  }

  imgui.SameLine(0, px(6))
  // The run gate, SHOWN rather than only enforced. `script run` refuses a chart whose blocks are not
  // usable yet and prints why - to stderr, which the SHIPPED build does not even have a console for
  // (release main-module is -subsystem:windows), and while working offline it is the answer you most
  // need. So the button carries it:
  // amber with the count and the first reason. It stays CLICKABLE either way, because a chart made only
  // of flow/wait/var blocks genuinely does run with nothing attached (the t_* set is exactly that).
  blocked_count, blocked_why := ed_run_blockers(ed, f)
  run_col := blocked_count > 0 ? COL_WARN : COL_OK
  run_tip := running ? cstring("Restart it with what is saved  ('script run')") : cstring("Save, then run this chart")
  if blocked_count > 0 {
    run_tip = fmt.ctprintf("%d block(s) cannot run yet: %s", blocked_count, blocked_why)
  }
  if gui_icon_button("edrun", ICON_PLAY, running, run_tip, run_col) {
    if ed_save(ps, ed) {
      if running {
        panel_enqueue(ps, "script stop")
      }
      panel_enqueue(ps, fmt.tprintf("script run %s", strings.trim_space(panel_buf_str(ed.name_buf[:]))))
    }
  }
  // TRANSPORT, on the editor's own toolbar rather than only on the dock behind it. Watching a run is
  // something you do WHILE looking at the list - the log strip under it says which rule took over and
  // why - so having to close the editor to reach the dock's buttons made the one view that could
  // explain a run the one view that could not drive it.
  //
  // Every button is an enqueued REPL command, not a direct call: the walker runs on the watcher thread
  // and the deferred queue is how the GUI has always crossed that line (see panel_enqueue).
  if running {
    imgui.SameLine(0, px(6))
    if f.script_paused {
      if gui_icon_button("edresume", ICON_PLAY, true, "Resume  ('script resume')", COL_OK) {
        panel_enqueue(ps, "script resume")
      }
    } else {
      if gui_icon_button("edpause", ICON_PAUSE, false, "Pause - freezes the whole machine, always-on behaviours included  ('script pause')") {
        panel_enqueue(ps, "script pause")
      }
    }
    imgui.SameLine(0, px(6))
    if gui_icon_button("edreset", ICON_REPLAY, false, "Rewind to the start node  ('script reset')") {
      panel_enqueue(ps, "script reset")
    }
  }
  // THE STEP BUTTON IS GONE. Single-stepping froze the pc walker and advanced it one instruction at a
  // time, which is a coherent thing to do to a program parked at a node and an incoherent one to do to
  // a list that re-arbitrates every tick: freezing the walk would leave arbitration running and hand
  // control to a different rule between your steps. The run log is what replaced it - it says which
  // rule took over and why, which is the question stepping was being used to answer.
  if running {
    imgui.SameLine(0, px(6))
    if gui_icon_button("edstop", ICON_STOP, false, "Stop the run  ('script stop')", COL_BAD) {
      panel_enqueue(ps, "script stop")
    }
  }

  imgui.SameLine(0, px(12))
  if gui_icon_button("edtrace", ICON_TRACE, ed.trace_open, ed.trace_open ? "Hide the run log" : "Show the run log - what the chart did, step by step") {
    ed.trace_open = !ed.trace_open
    ed.trace_follow = true
  }

  // Undo has a BUTTON as well as Ctrl+Z. A shortcut nobody can see is a feature nobody finds, and the
  // pair also says out loud that edits here are reversible - which is the thing that makes a canvas
  // safe to experiment on.
  // LATCHED into a local, and that is a bug fix rather than a tidy-up. `if len(ed.undo) == 0` evaluated
  // twice around a button whose handler POPS ed.undo means: with exactly one snapshot left, the
  // BeginDisabled is skipped (len is 1), the click undoes it, and the closing test now reads len == 0 and
  // calls EndDisabled with nothing open - "Calling EndDisabled() too many times!" and the window dies.
  // Undoing the last edit is not an exotic case; it is what you do after trying one thing.
  imgui.SameLine(0, px(12))
  no_undo := len(ed.undo) == 0
  if no_undo {
    imgui.BeginDisabled()
  }
  if gui_icon_button("edundo", ICON_UNDO, false, "Undo  (Ctrl+Z)") {
    ed_undo(ed)
  }
  if no_undo {
    imgui.EndDisabled()
  }
  imgui.SameLine(0, px(6))
  no_redo := len(ed.redo) == 0
  if no_redo {
    imgui.BeginDisabled()
  }
  if gui_icon_button("edredo", ICON_REDO, false, "Redo  (Ctrl+Y)") {
    ed_redo(ed)
  }
  if no_redo {
    imgui.EndDisabled()
  }

  // Import a route drawn on the map. OpenPopup and BeginPopup both run HERE, in this window - the
  // palette's comment above explains why that matters: a popup's id comes from the current window's id
  // stack, so opening one from a row whose BeginPopup lives in another window silently never appears.
  imgui.SameLine(0, px(6))
  if gui_icon_button("edwaypoints", ICON_FLAG, false, "Insert a waypoint route as walk_to nodes") {
    imgui.OpenPopup("##edwaypointpick")
  }
  if imgui.BeginPopup("##edwaypointpick") {
    names := waypoint_list_names()
    if len(names) == 0 {
      imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
      imgui.TextUnformatted("No saved routes - draw one on the radar (W) and save it.")
      imgui.PopStyleColor(1)
    }
    for set_name in names {
      set, ok := waypoint_read(set_name)
      if !ok {
        continue
      }
      defer waypoint_set_free(&set)
      if len(set.waypoints) == 0 {
        continue // an empty route would insert nothing and read as a broken button
      }
      if imgui.Selectable(fmt.ctprintf("%s  (%d point%s)", set_name, len(set.waypoints), len(set.waypoints) == 1 ? "" : "s")) {
        ed_import_waypoint_set(ed, set)
      }
    }
    imgui.EndPopup()
  }

  imgui.SameLine(0, px(12))
  gui_icon_button("edhelp", ICON_HELP, false, ED_HOW_IT_READS) // hover-only: the tooltip IS the button

  // ALWAYS ON, right-aligned on its own end of the row. It is not an edit - it is what this behaviour
  // does when you are not looking at it - so it sits apart from the buttons that change the document.
  //
  // One toggle where there used to be a button and a sentence beside it. The label names the THING and
  // the fill names the state, which is the contract every other toggle in this UI already keeps; the
  // sentence the pair used to spell out is the tooltip.
  armed := armed_watcher_enabled_in_frame(f, ed.doc.name)
  if len(ed.doc.rules) > 0 {
    // Arming reads the FILE, so an unsaved edit would arm something other than what is on screen.
    blocked := !armed && (ed.dirty || !bhv_exists(ed.doc.name))
    label := cstring("Always on")
    imgui.SameLine(0, 0)
    imgui.SetCursorPosX(imgui.GetCursorPosX() + imgui.GetContentRegionAvail().x - gui_text_button_w(label, 14))
    if blocked {
      imgui.BeginDisabled()
    }
    tip := armed \
    ? cstring("ON: these rules are read above whatever else is running, even when nothing is running. Click to stop.") \
    : (blocked \
      ? cstring("Save it first. Arming reads the FILE, so an unsaved edit would arm something other than what is on screen.") \
      : cstring("OFF: it runs only when you start it. Turn this on and its rules are read above whatever else is running, even when nothing is."))
    if gui_text_button("edarm", label, ICON_BTN, 14, armed, tip, COL_OK) {
      panel_enqueue(ps, fmt.tprintf("alwayson %s %s", armed ? "off" : "on", ed.doc.name))
    }
    if blocked {
      imgui.EndDisabled()
    }
  }

  editor_context_strip(ed, f, problems, armed)
  ed_status_banner(ed, running)
  imgui.Separator()
}

// How a rule list is read, in the one place it is still spelled out. It used to be a paragraph at the
// top of the list, above the rules, permanently - which is the shape of a thing you read once and then
// scroll past forever. On a hover it costs nothing and it is still there the day you need it.
ED_HOW_IT_READS ::
  "Every tick the list is read from the top and the FIRST rule whose WHEN holds runs its steps.\n\n" +
  "A rule higher in the list interrupts one lower down, and the lower one resumes where it was. " +
  "So the ORDER is what decides urgency - move a rule up to make it more important."

// ROW TWO: what the document IS, as chips, plus the linter's verdict on the far end. Dim, one line, and
// every chip is a way into the thing it names - which is what earns them the row a paragraph used to
// have.
@(private = "file")
editor_context_strip :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, problems: []Chart_Problem, armed: bool) {
  imgui.Dummy({0, px(2)})
  rules := fmt.ctprintf("%d rule%s", len(ed.doc.rules), len(ed.doc.rules) == 1 ? "" : "s")
  if gui_chip("edcrules", rules, COL_TEXT_DIM, false, "How many rules this behaviour has. Position is urgency: the first one whose WHEN holds is the one that runs.") {
    ed.open_rule = 0 // collapse everything: the count is about the list as a whole
  }

  imgui.SameLine(0, px(6))
  route := ed.doc.route == "" ? cstring("no route") : fmt.ctprintf("route %s", ed.doc.route)
  if gui_chip("edcroute", route, ed.doc.route == "" ? COL_TEXT_DIM : COL_ACCENT, ed.doc.route != "", "The waypoint set a 'patrol' step walks. Click to change it.") {
    ed.settings_open = true
  }

  if ed.doc.settings.reach_gate == .Off {
    imgui.SameLine(0, px(6))
    if gui_chip("edccoll", "collision off", COL_WARN, true, "This behaviour picks and approaches monsters without checking the path is clear. Click to change it.") {
      ed.settings_open = true
    }
  }
  // Anything else it states about how it farms, as one count rather than a chip each - the header is a
  // one-line identity strip, and a behaviour that tunes five knobs would otherwise push the rest off it.
  if tuned := behaviour_settings_tuned_count(ed.doc.settings); tuned > 0 {
    imgui.SameLine(0, px(6))
    if gui_chip(
      "edctune",
      fmt.ctprintf("%d tuned", tuned),
      COL_ACCENT,
      true,
      "This behaviour states some of its own farming settings, which win over yours while it runs. Click to see them.",
    ) {
      ed.settings_open = true
    }
  }
  if armed {
    imgui.SameLine(0, px(6))
    gui_chip("edcarm", "always on", COL_OK, true, "Armed: its rules are read above whatever else is running.")
  }

  // THE LINT BADGE, right-aligned. Silent when the behaviour is clean - a permanent green "0 problems"
  // trains you to stop reading the spot, and then the day it says something you do not see it.
  errors := script_lint_count(problems, .Error)
  warnings := script_lint_count(problems, .Warning)
  if errors + warnings == 0 {
    return
  }
  text: cstring
  switch {
  case errors > 0 && warnings > 0:
    text = fmt.ctprintf("%d error%s, %d warning%s", errors, errors == 1 ? "" : "s", warnings, warnings == 1 ? "" : "s")
  case errors > 0:
    text = fmt.ctprintf("%d error%s", errors, errors == 1 ? "" : "s")
  case:
    text = fmt.ctprintf("%d warning%s", warnings, warnings == 1 ? "" : "s")
  }
  imgui.SameLine(0, 0)
  imgui.SetCursorPosX(imgui.GetCursorPosX() + imgui.GetContentRegionAvail().x - gui_chip_w(text))
  if gui_chip("edcproblems", text, errors > 0 ? COL_BAD : COL_WARN, true, "What the linter found. Every row jumps to the rule it is about.") {
    ed.problems_open = true
  }
}

// One line of standing status - the save result, or a warning that is true right now - as a tinted
// full-width strip UNDER the controls.
//
// It used to be a bare sentence SameLine'd onto the end of the toolbar, where a long one (the shadow
// warning is the long one) ran to the window edge and read as a stray yellow label floating next to the
// buttons rather than as something the document was telling you. A banner is the shape of that message:
// it owns a row, it is the width of the thing it is about, and it disappears when there is nothing to say.
@(private = "file")
ed_status_banner :: proc(ed: ^Gui_Editor, running: bool) {
  msg: cstring
  col: imgui.Vec4
  switch {
  case ed.msg != "" && rl.GetTime() - ed.msg_at < 8:
    msg, col = fmt.ctprintf("%s", ed.msg), ed.msg_bad ? COL_BAD : COL_OK
  case running && ed.dirty:
    msg, col = "it is running the SAVED version - save and re-run to apply these edits", COL_TEXT_DIM
  case:
    return
  }

  padx, pady := px(10), px(5)
  h := imgui.GetTextLineHeight() + pady * 2
  w := imgui.GetContentRegionAvail().x
  p := imgui.GetCursorScreenPos()
  imgui.Dummy({w, h})

  dl := imgui.GetWindowDrawList()
  r := px(6)
  imgui.DrawList_AddRectFilled(dl, p, {p.x + w, p.y + h}, u32_of(tint(col, 0.12)), r)
  imgui.DrawList_AddRect(dl, p, {p.x + w, p.y + h}, u32_of(tint(col, 0.40)), r)
  imgui.DrawList_AddText(dl, {p.x + padx, p.y + pady}, u32_of(col), msg)
}

// Is <name> one of the enabled global interrupts? Off the Gui_Frame snapshot - the draw phase may not
// read the session, and "which are armed" is session state that the watcher can change under us.
@(private = "file")
armed_watcher_enabled_in_frame :: proc(f: ^Gui_Frame, name: string) -> bool {
  for i in 0 ..< f.armed_watcher_count {
    if f.armed[i].name == name {
      return true
    }
  }
  return false
}

// Write the document out. Returns whether it landed, so "save then run" does not run a stale file.
@(private = "file")
ed_save :: proc(ps: ^Panel_State, ed: ^Gui_Editor) -> bool {
  name := strings.trim_space(panel_buf_str(ed.name_buf[:]))
  if !bhv_name_ok(name) {
    ed_msg(ed, BHV_NAME_RULE, true)
    return false
  }
  if len(ed.doc.rules) == 0 {
    ed_msg(ed, "nothing to save - add a rule first", true)
    return false
  }
  if name != ed.doc.name {
    delete(ed.doc.name)
    ed.doc.name = strings.clone(name)
  }
  if !bhv_save(&ed.doc) {
    ed_msg(ed, "write failed - the console says why", true)
    return false
  }
  ed.dirty = false
  // THE LINTER, rather than the two checks that used to live here by hand (a blank required argument and
  // a watcher with no body). Both are still reported - script_lint covers them and eight more - and the
  // point of routing through it is that the save message and the Problems tab can never disagree about
  // whether a chart is in good shape.
  //
  // A save is never REFUSED for a lint problem. The chart is yours, half-finished work is a normal state
  // to save in, and a save button that argues would just teach you to distrust it. Notes are left out of
  // the count on purpose: they are true of plenty of finished charts.
  problems := script_lint(&ed.doc)
  errors := script_lint_count(problems, .Error)
  warnings := script_lint_count(problems, .Warning)
  switch {
  case errors > 0:
    ed_msg(ed, fmt.tprintf("saved %s.bhv - %d problem(s) to fix, see the badge above", name, errors + warnings), true)
  case warnings > 0:
    ed_msg(ed, fmt.tprintf("saved %s.bhv - %d warning(s), see the badge above", name, warnings), true)
  case:
    ed_msg(ed, fmt.tprintf("saved %s.bhv", name), false)
  }
  ps.browser_rescan = true
  return true
}

ED_TEXT_BUFFER_SIZE :: 128
ED_TEXT_CONDITION :: 2
ED_TEXT_UNTIL :: ED_TEXT_CONDITION + SCRIPT_MAX_CONDITION_ROWS * 2
ED_TEXT_BUFFERS_PER_STEP :: ED_TEXT_UNTIL + SCRIPT_MAX_CONDITION_ROWS * 2

// One text buffer per string argument per row, because every row of the list is on screen. See the
// comment on Gui_Editor.text_buffers for why this is re-seeded on a revision counter, not per frame.
@(private = "file")
ed_seed_text_buffers :: proc(ed: ^Gui_Editor) {
  // Rules contribute one WINDOW per rule (its WHEN) plus one per step of its DO, laid out in the same
  // flat array and in the same reading order. Counting them the same way it indexes them is what keeps
  // the stride honest - getting those two out of step is the bug this seeding already carries a comment
  // about (a stride of 6 against a seed of 18 showed every row its neighbour's arguments).
  count := ed_slot_count(ed)
  need := count * ED_TEXT_BUFFERS_PER_STEP
  if ed.options_seeded_revision == ed.options_revision && ed.options_seeded_step_count == count && len(ed.text_buffers) == need {
    return
  }
  resize(&ed.text_buffers, need)
  slot := 0
  for &rule in ed.doc.rules {
    ed_seed_condition_text_buffers(ed_slot(ed, slot), rule.condition)
    slot += 1
    for s in rule.steps {
      ed_seed_step_text_buffers(ed_slot(ed, slot), s)
      slot += 1
    }
  }
  ed.options_seeded_revision = ed.options_revision
  ed.options_seeded_step_count = count
}

// One row's window into the flat buffer array. Bounds-checked and returning nil past the end rather
// than slicing blind: the seeding runs before the list draws, but a structural edit deferred to the
// end of a frame means the list can walk one more row than the array was sized for.
@(private = "file")
ed_slot :: proc(ed: ^Gui_Editor, slot: int) -> [][ED_TEXT_BUFFER_SIZE]u8 {
  b := slot * ED_TEXT_BUFFERS_PER_STEP
  if b < 0 || b + ED_TEXT_BUFFERS_PER_STEP > len(ed.text_buffers) {
    return nil
  }
  return ed.text_buffers[b:b + ED_TEXT_BUFFERS_PER_STEP]
}

// How many text-buffer windows this document needs. ONE definition, used by the seeding above and by
// the indexing in the card list - see the stride note there.
@(private = "file")
ed_slot_count :: proc(ed: ^Gui_Editor) -> int {
  n := 0
  for rule in ed.doc.rules {
    n += 1 + len(rule.steps) // the WHEN, then each step of the DO
  }
  return n
}

// ===========================================================================
// The rule list
// ===========================================================================
//
// One CARD per rule, top to bottom, in priority order. A card is the name you gave the rule, then one
// line for its WHEN and one for each step of its DO - each an icon plus the shortest true phrase
// script_prose.odin can produce, clipped to the room there is and readable in full on hover. Click a
// card and it expands IN PLACE into the editors; click it again and it closes. One open at a time,
// because two is the wall of text this replaced.
//
// The expanded form is built out of the SAME widgets a step's arguments always used
// (ed_condition_editor, ed_action_editor, ed_params). That is not reuse for its own sake: a rule's WHEN
// is a Script_Condition and a rule's step is a Script_Step, so any widget that could edit one before
// can edit one now. What changed is the container, and only the container.

ED_ROW_BTN :: f32(22) // the small square buttons that live on a card's row, not on the toolbar
ED_ROW_ICON :: f32(18) // the icon gutter on a summary line

// A structural edit, held until the walk over ed.doc.rules is over. Adding or deleting a row
// re-allocates the array, and doing that mid-walk would leave the `for &rule` loop holding a pointer
// into freed memory - the same reason the browser honours its open request after its list ends.
@(private = "file")
Editor_Edit :: struct {
  add_rule:       bool,
  add_step_to:    Node_Id,
  duplicate_rule: Node_Id,
  delete_rule:    Node_Id,
  delete_step:    Node_Id,
  move_rule:      Node_Id,
  rule_delta:     int,
  move_step:      Node_Id,
  step_delta:     int,
}

@(private = "file")
editor_rule_list :: proc(ed: ^Gui_Editor, f: ^Gui_Frame) {
  ed_seed_text_buffers(ed)
  if len(ed.doc.rules) == 0 {
    editor_empty_state(ed)
    return
  }
  running := f.script_active && f.script_name == ed.doc.name
  edit: Editor_Edit

  // ONE channel split for the whole list rather than one per card. A card's fill has to land BEHIND
  // text that has already been submitted, and an ImGui draw list is append-only, so the background goes
  // to channel 0 and everything else to channel 1. The hard rule is that the merge always runs - an
  // unmerged split leaks into whatever draws next - which is why it is here and not inside the card.
  dl := imgui.GetWindowDrawList()
  imgui.DrawList_ChannelsSplit(dl, 2)
  imgui.DrawList_ChannelsSetCurrent(dl, 1)

  slot := 0
  for &rule, index in ed.doc.rules {
    imgui.PushIDInt(i32(index))
    editor_rule_card(ed, f, &rule, index, slot, &edit, dl, running)
    imgui.PopID()
    slot += 1 + len(rule.steps) // the WHEN, then each step of the DO - see ed_slot_count
    imgui.Dummy({0, px(CARD_GAP)})
  }

  imgui.DrawList_ChannelsMerge(dl)

  if imgui.Button("+ rule", {px(140), 0}) {
    edit.add_rule = true
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Add a rule at the BOTTOM of the list. Move it up to make it more urgent than the ones above it.")
  }
  imgui.Dummy({0, px(8)})
  editor_apply(ed, edit)
}

// A behaviour with nothing in it yet. It is the one screen with room to say what the thing IS, so it
// does - once, where it cannot be in the way of anything.
@(private = "file")
editor_empty_state :: proc(ed: ^Gui_Editor) {
  imgui.Dummy({0, px(16)})
  imgui.PushStyleColorImVec4(.Text, COL_TEXT)
  imgui.TextUnformatted("No rules yet.")
  imgui.PopStyleColor(1)
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.Dummy({0, px(6)})
  imgui.TextWrapped("A rule is one WHEN and what to DO about it. %s", ED_HOW_IT_READS)
  imgui.PopStyleColor(1)
  imgui.Dummy({0, px(12)})
  if imgui.Button("+ rule", {px(140), 0}) {
    ed_open_card(ed, ed_add_rule(ed))
  }
}

// The deferred edits, now that nothing holds a pointer into the arrays. One per frame is enough: every
// one of these is a click, and two of them cannot happen in the same frame.
@(private = "file")
editor_apply :: proc(ed: ^Gui_Editor, edit: Editor_Edit) {
  switch {
  case edit.add_rule:
    ed_open_card(ed, ed_add_rule(ed))
  case edit.add_step_to != 0:
    // Selected as it is created: a new step is `action` with no block chosen, and picking one is the
    // next thing you have to do, so the picker had better be the thing under the cursor.
    if id := ed_add_step(ed, edit.add_step_to, .Action); id != 0 {
      ed_sel_only(ed, id)
    }
  case edit.duplicate_rule != 0:
    if id := ed_duplicate_rule(ed, edit.duplicate_rule); id != 0 {
      ed_open_card(ed, id)
    }
  case edit.delete_rule != 0:
    ed_delete_rule(ed, edit.delete_rule)
  case edit.delete_step != 0:
    ed_delete_step(ed, edit.delete_step)
  case edit.move_rule != 0:
    ed_move_rule(ed, edit.move_rule, edit.rule_delta)
  case edit.move_step != 0:
    ed_move_step(ed, edit.move_step, edit.step_delta)
  }
}

// A copy of <id>, directly under it.
@(private = "file")
ed_duplicate_rule :: proc(ed: ^Gui_Editor, id: Node_Id) -> Node_Id {
  index := ed_rule_index(ed, id)
  if index < 0 {
    return 0
  }
  ed_snapshot(ed)
  twin := rule_clone(ed.doc.rules[index])
  // FRESH IDS. A clone carries every one of the original's, and a Node_Id is IDENTITY here - the trace
  // ring, the linter and the selection all address rows by it, and two rows answering to the same
  // number is the one thing none of them can cope with.
  next := ed_next_id(ed)
  twin.id = next
  next += 1
  for &s in twin.steps {
    s.id = next
    next += 1
  }
  twin.fires = 0
  inject_at(&ed.doc.rules, index + 1, twin)
  ed_touch(ed)
  return twin.id
}

// ONE CARD.
//
// Drawn as a group so its extent can be measured after the fact, then filled from channel 0 - see the
// split in editor_rule_list. The fill is a tint of the WHEN's category colour, which is the same signal
// the icons carry: one glance should say "this rule is about being attacked" before any word is read.
@(private = "file")
editor_rule_card :: proc(
  ed: ^Gui_Editor,
  f: ^Gui_Frame,
  rule: ^Rule,
  index, slot: int,
  edit: ^Editor_Edit,
  dl: ^imgui.DrawList,
  running: bool,
) {
  expanded := ed.open_rule == rule.id
  // Which rule has control, positionally - Gui_Frame.rules mirrors the RUNNING list in order, and the
  // gate above (same name) is what makes that comparison mean anything. The step marker below uses
  // script_node instead, which is an identity and needs no such assumption.
  live := running && index < f.rule_count && f.rules[index].live
  accent := ed_cat_color(event_cat(rule.condition.first_row))

  pad := px(CARD_PAD)
  avail := imgui.GetContentRegionAvail().x
  p0 := imgui.GetCursorScreenPos()

  // A rule that is turned off is drawn faded WHOLE rather than badged: "this one is skipped" is a fact
  // about the card, and a card you can still read at half strength says it without spending a word.
  faded := !rule.enabled
  if faded {
    imgui.PushStyleVar(.Alpha, imgui.GetStyle().Alpha * 0.45)
  }

  imgui.BeginGroup()
  imgui.Dummy({0, pad * 0.6})
  imgui.Indent(pad)

  editor_card_header(ed, rule, index, expanded, live, accent, avail - pad * 2, edit)
  // A click in the run log or the Problems popup asked for this row. Honoured after the header is
  // submitted, because SetScrollHereY works off the item just drawn.
  if ed.scroll_to != 0 && ed.scroll_to == rule.id {
    imgui.SetScrollHereY(0.2)
    ed.scroll_to = 0
  }

  imgui.Indent(px(CARD_INDENT) - pad)
  if expanded {
    editor_rule_body(ed, f, rule, slot, edit)
  } else {
    editor_card_summary(ed, f, rule, running)
  }
  imgui.Unindent(px(CARD_INDENT) - pad)

  imgui.Unindent(pad)
  imgui.Dummy({0, pad * 0.6})
  imgui.EndGroup()
  if faded {
    imgui.PopStyleVar(1)
  }

  // --- the card's own pixels, behind everything above.
  //
  // Faded by hand rather than by the style var: PushStyleVar(.Alpha) is popped by now, and it only ever
  // reached ImGui's own widgets anyway - a hand-drawn rect on the draw list never sees it. So an "off"
  // card would have kept full-strength chrome around half-strength contents.
  dim := faded ? f32(0.45) : f32(1)
  p1 := imgui.Vec2{p0.x + avail, imgui.GetItemRectMax().y}
  imgui.DrawList_ChannelsSetCurrent(dl, 0)
  fill := expanded ? tint(accent, 0.10) : tint(COL_TRACK, 0.75)
  imgui.DrawList_AddRectFilled(dl, p0, p1, u32_of(tint(fill, dim)), px(CARD_ROUND))
  border := live ? COL_ACCENT : (expanded ? tint(accent, 0.55) : COL_BORDER)
  imgui.DrawList_AddRect(dl, p0, p1, u32_of(tint(border, dim)), px(CARD_ROUND), {}, live ? px(2) : px(1))
  // The accent bar, clipped to the card's rounding by sitting a hair inside it.
  imgui.DrawList_AddRectFilled(
    dl,
    {p0.x + px(1), p0.y + px(3)},
    {p0.x + px(1) + px(CARD_BAR_W), p1.y - px(3)},
    u32_of(tint(accent, 0.9 * dim)),
    px(CARD_BAR_W) * 0.5,
  )
  imgui.DrawList_ChannelsSetCurrent(dl, 1)
}

// The headline row: the ordinal, the rule's own name, and the controls that act on the rule as a whole.
// Everything on it is right-aligned against a hit area sized to what is left, so the name can be as
// long as it likes without ever pushing a button off the card.
@(private = "file")
editor_card_header :: proc(
  ed: ^Gui_Editor,
  rule: ^Rule,
  index: int,
  expanded, live: bool,
  accent: imgui.Vec4,
  row_w: f32,
  edit: ^Editor_Edit,
) {
  once_label := cstring("once")
  while_label := cstring("while")
  btn := px(ED_ROW_BTN)
  controls_w := gui_chip_w(once_label) + gui_chip_w(while_label) + btn * 3 + px(4) + px(14) + px(4) * 2
  head_h := max(gui_chip_h(), btn)
  head_w := max(px(60), row_w - controls_w - px(8))

  hp := imgui.GetCursorScreenPos()
  if imgui.InvisibleButton("##head", {head_w, head_h}) {
    ed_open_card(ed, rule.id)
  }
  hot := imgui.IsItemHovered()
  if hot {
    imgui.SetTooltip("%s", expanded ? cstring("Close this rule") : cstring("Open this rule - its name, what selects it, and what it does"))
  }

  // The ordinal, in a disc. Position IS urgency in this model, so the number is not decoration - it is
  // the one property of a rule you cannot read off its own contents. The disc goes solid accent while
  // this rule HAS THE TICK, which is the cheapest possible answer to "why is it doing that".
  dl := imgui.GetWindowDrawList()
  r := math.round(head_h * 0.42)
  cx, cy := hp.x + r, hp.y + head_h * 0.5
  disc := live ? COL_ACCENT : accent
  imgui.DrawList_AddCircleFilled(dl, {cx, cy}, r, u32_of(tint(disc, live ? 0.95 : (hot ? 0.42 : 0.28))))
  ordinal := fmt.ctprintf("%d", index + 1)
  osz := imgui.CalcTextSize(ordinal)
  imgui.DrawList_AddText(dl, {math.round(cx - osz.x * 0.5), math.round(cy - osz.y * 0.5)}, u32_of(live ? COL_SURFACE : accent), ordinal)

  tx := cx + r + px(10)
  named := strings.trim_space(rule.label) != ""
  title := named ? rule.label : "(unnamed rule)"
  imgui.DrawList_AddText(
    dl,
    {tx, math.round(hp.y + (head_h - imgui.GetTextLineHeight()) * 0.5)},
    u32_of(named ? COL_TEXT : tint(COL_TEXT_DIM, 0.9)),
    gui_fit(title, hp.x + head_w - tx),
  )

  // --- once / while, as two chips rather than one checkbox with a sentence after it. Both options are
  // on screen and the filled one is the answer, which is a state you can read without clicking it.
  imgui.SameLine(0, px(8))
  if gui_chip("fireonce", once_label, COL_ACCENT, rule.fire_on_edge, ED_FIRE_ONCE_TIP) && !rule.fire_on_edge {
    ed_snapshot(ed)
    rule.fire_on_edge = true
    ed.dirty = true
  }
  imgui.SameLine(0, px(4))
  if gui_chip("firewhile", while_label, COL_ACCENT, !rule.fire_on_edge, ED_FIRE_WHILE_TIP) && rule.fire_on_edge {
    ed_snapshot(ed)
    rule.fire_on_edge = false
    ed.dirty = true
  }

  imgui.SameLine(0, px(14))
  first := index == 0
  if first {
    imgui.BeginDisabled()
  }
  if gui_icon_button("up", ICON_ARROW_UP, false, "Move up - this rule then interrupts the one it passed", nil, ED_ROW_BTN) {
    edit.move_rule, edit.rule_delta = rule.id, -1
  }
  if first {
    imgui.EndDisabled()
  }
  imgui.SameLine(0, px(4))
  last := index >= len(ed.doc.rules) - 1
  if last {
    imgui.BeginDisabled()
  }
  if gui_icon_button("down", ICON_ARROW_DOWN, false, "Move down - the rule it passed now interrupts this one", nil, ED_ROW_BTN) {
    edit.move_rule, edit.rule_delta = rule.id, 1
  }
  if last {
    imgui.EndDisabled()
  }

  imgui.SameLine(0, px(4))
  if gui_icon_button("more", ICON_MORE, false, "More - turn it off, duplicate it, delete it", nil, ED_ROW_BTN) {
    imgui.OpenPopup("##rulemenu")
  }
  if imgui.BeginPopup("##rulemenu") {
    if imgui.Selectable(rule.enabled ? "Turn off" : "Turn on") {
      ed_snapshot(ed)
      rule.enabled = !rule.enabled
      ed.dirty = true
    }
    if imgui.IsItemHovered() {
      imgui.SetTooltip("A rule that is off is skipped entirely - the way to isolate one without deleting it.")
    }
    if imgui.Selectable("Duplicate") {
      edit.duplicate_rule = rule.id
    }
    imgui.Separator()
    imgui.PushStyleColorImVec4(.Text, COL_BAD)
    if imgui.Selectable("Delete") {
      edit.delete_rule = rule.id
    }
    imgui.PopStyleColor(1)
    imgui.EndPopup()
  }
}

ED_FIRE_ONCE_TIP ::
  "ONCE: fires the moment its WHEN becomes true and runs its steps to the end, even if the condition " +
  "goes false underneath it. Re-arms when the condition goes false again."
ED_FIRE_WHILE_TIP :: "WHILE: runs for as long as its WHEN holds, and is stopped the moment it does not."

// The collapsed body: what this rule watches for, and what it does about it, one line each.
@(private = "file")
editor_card_summary :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, rule: ^Rule, running: bool) {
  when_tip := fmt.ctprintf(
    "%s\n\n%s",
    condition_title(rule.condition),
    condition_row_count(rule.condition) > 1 \
    ? (rule.condition.match_any ? "Any one of these rows holding is enough." : "Every one of these rows has to hold.") \
    : event_blurb(rule.condition.first_row),
  )
  if editor_summary_row(
    "##when",
    ed_cat_icon(event_cat(rule.condition.first_row)),
    ed_cat_color(event_cat(rule.condition.first_row)),
    "WHEN",
    condition_title(rule.condition),
    condition_params_line(rule.condition),
    when_tip,
    false,
    false,
  ) {
    ed_open_card(ed, rule.id)
  }

  for s, index in rule.steps {
    imgui.PushIDInt(i32(index))
    // The live marker is an IDENTITY match, not a positional one: script_node names the step actually
    // executing, so it stays right even while you are editing the list it points into.
    here := running && f.script_node == s.id
    if editor_summary_row(
      "##step",
      ed_node_icon(s),
      here ? COL_ACCENT : ed_node_color(s),
      fmt.ctprintf("%d", index + 1),
      block_title(s),
      step_params_line(s),
      fmt.ctprintf("%s\n\n%s", block_title(s), block_blurb(s)),
      false,
      here,
    ) {
      ed_open_card(ed, rule.id)
    }
    imgui.PopID()
  }
  if len(rule.steps) == 0 {
    if editor_summary_row("##empty", ICON_ADD, COL_TEXT_DIM, "", "nothing yet - open it and add a step", "", nil, true, false) {
      ed_open_card(ed, rule.id)
    }
  }
}

// One line of a collapsed card: an icon, a short lead, the phrase, and whatever values were tuned on it
// dim on the right. Everything is FITTED to the room actually left over and the whole row is one hover
// target - the full text is the tooltip, which is the trade this redesign is built on: the screen shows
// the shape, the pointer gets the detail.
@(private = "file")
editor_summary_row :: proc(
  id: cstring, // distinct per row WITHIN a card: the WHEN and the "nothing yet" line share its id scope
  icon: rune,
  icon_col: imgui.Vec4,
  lead: cstring,
  text, detail: string,
  tip: cstring,
  dim, live: bool,
) -> bool {
  h := imgui.GetTextLineHeight() + px(5)
  w := max(px(60), imgui.GetContentRegionAvail().x - px(CARD_PAD))
  p := imgui.GetCursorScreenPos()
  clicked := imgui.InvisibleButton(id, {w, h})
  hot := imgui.IsItemHovered()

  dl := imgui.GetWindowDrawList()
  ty := math.round(p.y + (h - imgui.GetTextLineHeight()) * 0.5)
  if live {
    // A dot in the left margin for the step actually running. It sits OUTSIDE the icon gutter so it
    // cannot be mistaken for part of the block's own iconography.
    imgui.DrawList_AddCircleFilled(dl, {p.x - px(7), p.y + h * 0.5}, px(3), u32_of(COL_ACCENT))
  }
  gui_draw_icon(dl, p.x + px(ED_ROW_ICON) * 0.5, p.y + h * 0.5, icon, tint(icon_col, hot ? 1.0 : 0.85))

  x := p.x + px(ED_ROW_ICON) + px(6)
  if lead != "" {
    imgui.DrawList_AddText(dl, {x, ty}, u32_of(tint(icon_col, 0.9)), lead)
    x += imgui.CalcTextSize(lead).x + px(8)
  }
  right := p.x + w
  reserved := f32(0)
  if detail != "" {
    // Half the remaining room, at most: the phrase is the sentence and the values are the footnote, so
    // a long argument list gets clipped before the thing it is an argument to does.
    shown := gui_fit(detail, (right - x) * 0.5)
    if wide := imgui.CalcTextSize(shown).x; wide > 0 {
      imgui.DrawList_AddText(dl, {right - wide, ty}, u32_of(tint(COL_TEXT_DIM, 0.95)), shown)
      reserved = wide + px(12)
    }
  }
  imgui.DrawList_AddText(dl, {x, ty}, u32_of(dim ? COL_TEXT_DIM : (live ? COL_ACCENT : COL_TEXT)), gui_fit(text, right - x - reserved))
  if tip != nil && hot {
    imgui.SetTooltip("%s", tip)
  }
  return clicked
}

// The expanded body: the same three questions the card answers collapsed, now as editors. Nothing here
// is new machinery - it is the inspector's forms, hosted by the row they are about instead of by a
// panel off to one side.
@(private = "file")
editor_rule_body :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, rule: ^Rule, slot: int, edit: ^Editor_Edit) {
  if ed.rule_label_for != rule.id {
    panel_buf_set(ed.rule_label_buffer[:], rule.label)
    ed.rule_label_for = rule.id
  }
  imgui.Dummy({0, px(2)})
  imgui.SetNextItemWidth(-px(CARD_PAD))
  if imgui.InputTextWithHint(
    "##rulelabel",
    "name this rule - what is it for?",
    cstring(raw_data(ed.rule_label_buffer[:])),
    len(ed.rule_label_buffer),
  ) {
    delete(rule.label)
    rule.label = strings.clone(strings.trim_space(panel_buf_str(ed.rule_label_buffer[:])))
    ed.dirty = true
  }
  if imgui.IsItemActivated() {
    ed_snapshot(ed)
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("The card's headline, and what the run log and the dock say when this rule takes over.")
  }

  editor_section("WHEN", ed_cat_color(.Sense), "What has to be true for this rule to be the one that runs.")
  // The SAME editor a step's condition gets, which is the whole reason the rule model cost so little
  // UI: a rule's WHEN is a Script_Condition. It passes nil for the step, which ed_params documents as
  // the case where there is no caption to rebuild.
  ed_condition_editor(ed, nil, &rule.condition, f, "rulewhen", ed_win(ed_slot(ed, slot), ED_TEXT_CONDITION, ED_TEXT_UNTIL))

  editor_section("DO", ed_cat_color(.Combat), "In order, top to bottom. A step that fails stops the rest of them.")
  for &s, index in rule.steps {
    imgui.PushIDInt(i32(index))
    editor_step_editor(ed, f, &s, index, len(rule.steps), slot + 1 + index, edit)
    imgui.PopID()
  }
  if len(rule.steps) == 0 {
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextUnformatted("nothing yet")
    imgui.PopStyleColor(1)
  }
  imgui.Dummy({0, px(4)})
  if imgui.SmallButton("+ step") {
    edit.add_step_to = rule.id
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Add a step to this rule's DO.")
  }
  imgui.Dummy({0, px(2)})
}

// A heading inside an open card. Coloured by the category it is about, with the sentence that used to
// sit permanently under it moved onto the hover.
@(private = "file")
editor_section :: proc(label: cstring, col: imgui.Vec4, tip: cstring) {
  imgui.Dummy({0, px(8)})
  imgui.PushStyleColorImVec4(.Text, tint(col, 0.95))
  imgui.TextUnformatted(label)
  imgui.PopStyleColor(1)
  if imgui.IsItemHovered() {
    imgui.SetTooltip("%s", tip)
  }
  imgui.Dummy({0, px(2)})
}

// ONE STEP, expanded: which shape it is, which block, that block's arguments, and an optional early-out.
@(private = "file")
editor_step_editor :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, s: ^Script_Step, index, count, slot: int, edit: ^Editor_Edit) {
  window := ed_slot(ed, slot)
  btn := px(ED_ROW_BTN)
  imgui.Dummy({0, px(4)})

  // The row's own header: ordinal, shape, and where it sits. `kind` is a combo rather than two buttons
  // because the two shapes hold the same payload and differ only in what is done with it - swapping is
  // an edit, not a delete-and-recreate.
  imgui.PushStyleColorImVec4(.Text, ed_node_color(s^))
  imgui.TextUnformatted(fmt.ctprintf("%d", index + 1))
  imgui.PopStyleColor(1)
  imgui.SameLine(0, px(8))
  imgui.SetNextItemWidth(px(110))
  if imgui.BeginCombo("##op", fmt.ctprintf("%s", BHV_OP_NAMES[s.op])) {
    ed_op_choice(ed, s, .Action, "action - do something")
    ed_op_choice(ed, s, .Wait_For, "wait_for - stay on this step until the condition holds")
    imgui.EndCombo()
  }

  imgui.SameLine(0, 0)
  imgui.SetCursorPosX(imgui.GetCursorPosX() + imgui.GetContentRegionAvail().x - px(CARD_PAD) - btn * 3 - px(4) * 2)
  first := index == 0
  if first {
    imgui.BeginDisabled()
  }
  if gui_icon_button("sup", ICON_ARROW_UP, false, "Run this step earlier", nil, ED_ROW_BTN) {
    edit.move_step, edit.step_delta = s.id, -1
  }
  if first {
    imgui.EndDisabled()
  }
  imgui.SameLine(0, px(4))
  last := index >= count - 1
  if last {
    imgui.BeginDisabled()
  }
  if gui_icon_button("sdown", ICON_ARROW_DOWN, false, "Run this step later", nil, ED_ROW_BTN) {
    edit.move_step, edit.step_delta = s.id, 1
  }
  if last {
    imgui.EndDisabled()
  }
  imgui.SameLine(0, px(4))
  if gui_icon_button("sdel", ICON_CLOSE, false, "Remove this step", COL_BAD, ED_ROW_BTN) {
    edit.delete_step = s.id
  }

  switch s.op {
  case .Action:
    ed_action_editor(ed, s, f, ed_win(window, 0, 2))
    // A long-running action can end early. Only an action: a wait_for IS its condition.
    has := s.has_until
    if imgui.Checkbox("end early when...", &has) {
      ed_snapshot(ed)
      s.has_until = has
      if has && s.until.kind == .None {
        ed_set_event_kind(ed, s, &s.until, .Always)
      }
      ed_relabel(s)
      ed.dirty = true
    }
    if imgui.IsItemHovered() {
      imgui.SetTooltip("Stop this block the moment something else becomes true, instead of letting it run to its own end.")
    }
    if s.has_until {
      ed_condition_editor(ed, s, &s.until, f, "until", ed_win(window, ED_TEXT_UNTIL, ED_TEXT_BUFFERS_PER_STEP))
    }
  case .Wait_For:
    ed_condition_editor(ed, s, &s.condition, f, "cond", ed_win(window, ED_TEXT_CONDITION, ED_TEXT_UNTIL))
  }
}

// A sub-window of one row's text buffers, bounds-checked. nil in gives nil out, which every field
// widget already treats as "no buffer" - see the length tests in ed_params.
@(private = "file")
ed_win :: proc(window: [][ED_TEXT_BUFFER_SIZE]u8, lo, hi: int) -> [][ED_TEXT_BUFFER_SIZE]u8 {
  if window == nil || hi > len(window) || lo < 0 || lo >= hi {
    return nil
  }
  return window[lo:hi]
}

// BEHAVIOUR SETTINGS: what the behaviour IS, rather than what it does.
//
// A popup, because these are three facts about the whole document and they do not change while you are
// authoring rules - which is exactly the shape of a thing that should be one click away rather than
// permanently occupying a third of the window. They used to be a tab in a sidebar, next to a
// per-selection inspector and a linter, three panels that had nothing to do with each other.
@(private = "file")
editor_settings_popup :: proc(ed: ^Gui_Editor) {
  if ed.settings_open {
    imgui.OpenPopup("##edsettings")
    ed.settings_open = false
  }
  imgui.SetNextWindowSize({px(420), 0})
  if !imgui.BeginPopup("##edsettings") {
    return
  }
  defer imgui.EndPopup()

  imgui.SeparatorText("Description")
  if ed.desc_buffer_for != ed.doc.name {
    panel_buf_set(ed.desc_buffer[:], ed.doc.desc)
    ed.desc_buffer_for = strings.clone(ed.doc.name, context.temp_allocator)
  }
  imgui.SetNextItemWidth(-1)
  if imgui.InputTextWithHint("##eddesc", "one line: what does this behaviour do?", cstring(raw_data(ed.desc_buffer[:])), len(ed.desc_buffer)) {
    delete(ed.doc.desc)
    ed.doc.desc = strings.clone(strings.trim_space(panel_buf_str(ed.desc_buffer[:])))
    ed.dirty = true
  }
  if imgui.IsItemActivated() {
    ed_snapshot(ed)
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Shown next to this behaviour's name in the browser. Without one, its tile is a bare filename.")
  }

  // THE ROUTE. Beside the rules rather than inside them, because a route is the one genuinely ORDERED
  // thing in this domain and it already has a better editor than any list could be - you draw it on the
  // map. `patrol` walks whatever is named here, one stop per turn, so anything more urgent gets its go
  // between stops.
  imgui.Dummy({0, px(8)})
  imgui.SeparatorText("Route")
  routes := waypoint_list_names()
  label := ed.doc.route == "" ? cstring("(none)") : fmt.ctprintf("%s", ed.doc.route)
  imgui.SetNextItemWidth(-1)
  if imgui.BeginCombo("##edroute", label) {
    if imgui.Selectable("(none)", ed.doc.route == "") {
      ed_snapshot(ed)
      delete(ed.doc.route)
      ed.doc.route = strings.clone("")
      ed.dirty = true
    }
    for name in routes {
      if imgui.Selectable(fmt.ctprintf("%s", name), name == ed.doc.route) {
        ed_snapshot(ed)
        delete(ed.doc.route)
        ed.doc.route = strings.clone(name)
        ed.dirty = true
      }
    }
    imgui.EndCombo()
  }
  imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.85))
  if len(routes) == 0 {
    imgui.TextWrapped("No saved routes. Draw one on the radar (mode W), then 'waypoints save <name>'.")
  } else {
    imgui.TextWrapped("The waypoint set a 'patrol' step walks. Drawn on the radar, saved with 'waypoints save <name>'.")
  }
  imgui.PopStyleColor(1)

  // THE FENCE. Same shape as the route above and for the same reason: the area the behaviour is allowed
  // to work in is drawn on the map, not written in a list. Applied when the run starts and PUT BACK when
  // it ends, so carrying one costs you nothing the next time you run something else.
  imgui.Dummy({0, px(8)})
  imgui.SeparatorText("Area")
  fences := fence_list_names()
  fence_label := ed.doc.fence == "" ? cstring("(anywhere)") : fmt.ctprintf("%s", ed.doc.fence)
  imgui.SetNextItemWidth(-1)
  if imgui.BeginCombo("##edfence", fence_label) {
    if imgui.Selectable("(anywhere)", ed.doc.fence == "") {
      ed_snapshot(ed)
      delete(ed.doc.fence)
      ed.doc.fence = strings.clone("")
      ed.dirty = true
    }
    for name in fences {
      if imgui.Selectable(fmt.ctprintf("%s", name), name == ed.doc.fence) {
        ed_snapshot(ed)
        delete(ed.doc.fence)
        ed.doc.fence = strings.clone(name)
        ed.dirty = true
      }
    }
    imgui.EndCombo()
  }
  imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.85))
  if len(fences) == 0 {
    imgui.TextWrapped("No saved areas. Draw one on the map (the zone tool, E) and press Save there.")
  } else {
    imgui.TextWrapped("Never target or walk outside this area while the behaviour runs. Your own fence is restored when it stops.")
  }
  imgui.PopStyleColor(1)

  imgui.Dummy({0, px(8)})
  imgui.SeparatorText("Collision")
  ignore := ed.doc.settings.reach_gate == .Off
  if imgui.Checkbox("ignore collision##edcoll", &ignore) {
    ed_snapshot(ed)
    // Unticking means .Inherit, not .On: "check the path" is asking for the normal behaviour, which is
    // whatever `reachgate` says, rather than an insistence that overrules it.
    ed.doc.settings.reach_gate = ignore ? .Off : .Inherit
    ed.dirty = true
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip(
      "Pick and approach monsters without checking the path is clear. For a map whose floor props do not " +
      "really block - most dungeons. Everywhere else it will happily walk you into a wall.",
    )
  }
  imgui.Dummy({0, px(4)})
}

// THE LINTER'S VERDICT, behind the badge that counts it. Same rows it always had - every one jumps to
// the rule it is about - hosted by the thing that told you there was something to read.
@(private = "file")
editor_problems_popup :: proc(ed: ^Gui_Editor, problems: []Chart_Problem) {
  if ed.problems_open {
    imgui.OpenPopup("##edproblems")
    ed.problems_open = false
  }
  imgui.SetNextWindowSize({px(520), 0})
  if !imgui.BeginPopup("##edproblems") {
    return
  }
  defer imgui.EndPopup()
  gui_ed_problems(ed, problems)
}

// Ctrl+Z / Ctrl+Y / Delete, at the IMGUI level rather than raylib's. The editor is modal, and
// gui_modal_up closes the radar's whole input gate while it is up, so a raylib poll never sees a key
// pressed in here - which is why the buttons carried these shortcuts in their tooltips for a long time
// while nothing was listening. Every one has a clickable twin, per CLAUDE.md, so all three are
// verifiable without a keyboard.
@(private = "file")
editor_shortcuts :: proc(ed: ^Gui_Editor) {
  // Not while a text field has the keyboard: Ctrl+Z belongs to the box you are typing in, and Delete
  // is a character.
  if imgui.GetIO().WantTextInput {
    return
  }
  ctrl :: imgui.KeyChord(imgui.Key.ImGuiMod_Ctrl)
  if imgui.IsKeyChordPressed(ctrl | imgui.KeyChord(imgui.Key.Z)) {
    ed_undo(ed)
  }
  if imgui.IsKeyChordPressed(ctrl | imgui.KeyChord(imgui.Key.Y)) {
    ed_redo(ed)
  }
  if imgui.IsKeyChordPressed(imgui.KeyChord(imgui.Key.Delete)) {
    ed_delete_selection(ed)
  }
}

@(private = "file")
ed_op_choice :: proc(ed: ^Gui_Editor, s: ^Script_Step, op: Script_Op, tip: cstring) {
  if imgui.Selectable(fmt.ctprintf("%s", BHV_OP_NAMES[op]), s.op == op) && s.op != op {
    s.op = op
    ed_relabel(s)
    ed_touch(ed)
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("%s", tip)
  }
}

// Both spellings in every row, same reason as the palette: the title is what you recognise, the name
// is what you would type on the command line, and they must never look like two different blocks.
@(private = "file")
ed_def_label :: proc(title, name: string) -> cstring {
  t := title != "" ? title : prose_title_of_name(name)
  return fmt.ctprintf("%s   -   %s", t, name)
}

@(private = "file")
ed_action_editor :: proc(ed: ^Gui_Editor, s: ^Script_Step, f: ^Gui_Frame, text_buffers: [][ED_TEXT_BUFFER_SIZE]u8) {
  cur := action_def(s.action.kind)
  // Full width MINUS the card's own padding. A negative item width is measured off the content region,
  // which knows about the indent on the LEFT and nothing about the margin the card wants on the right -
  // so a bare -1 runs the combo out past the card it is sitting in.
  imgui.SetNextItemWidth(-px(CARD_PAD))
  if imgui.BeginCombo("##edact", cur == nil ? "(pick a block)" : ed_def_label(cur.title, cur.name)) {
    for def in ACTIONS {
      // Same split as the palette (see ed_pal_row): only a NOT-BUILT block is unpickable. One that
      // merely needs an attach or a finder is a normal entry, drawn dim, with the reason on hover.
      if def.not_built {
        imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.7))
        imgui.TextUnformatted(fmt.ctprintf("[xx] %s", ed_def_label(def.title, def.name)))
        imgui.PopStyleColor(1)
        if imgui.IsItemHovered() {
          imgui.SetTooltip("%s", fmt.ctprintf("%s\n\nNot built yet: %s", def.blurb, def.not_built_why))
        }
        continue
      }
      usable := f.action_usable[def.kind]
      if !usable {
        imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.8))
      }
      if imgui.Selectable(ed_def_label(def.title, def.name), def.kind == s.action.kind) {
        ed_set_action_kind(ed, s, def.kind)
      }
      if !usable {
        imgui.PopStyleColor(1)
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip(
          "%s",
          usable \
          ? fmt.ctprintf("%s", def.blurb) \
          : fmt.ctprintf("%s\n\nCannot RUN yet: %s", def.blurb, f.action_why_not[def.kind]),
        )
      }
    }
    imgui.EndCombo()
  }
  if cur == nil {
    return
  }
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextWrapped("%s", fmt.ctprintf("%s", cur.blurb))
  imgui.PopStyleColor(1)
  ed_params(ed, s, "act", cur.params, &s.action.nums, &s.action.strs, text_buffers, f)
}


// A CONDITION, as rows: an All/Any selector and one line per event, each with its own NOT.
//
// This is what boolean logic looks like here, and why there was never an AND/OR node even when there
// was a canvas: a node would have meant a second kind of wire - a value feeding a control node - and a
// reader would have to keep both in their head. Rows are how a rule gets written down anyway, and they
// work identically in the three places a condition appears: a rule's WHEN, a wait_for, and an `until`.
@(private = "file")
ed_condition_editor :: proc(ed: ^Gui_Editor, s: ^Script_Step, condition: ^Script_Condition, f: ^Gui_Frame, id: cstring, text_buffers: [][ED_TEXT_BUFFER_SIZE]u8) {
  n := condition_row_count(condition^)
  // The joiner only appears once there is something to join. On a one-row condition it would be a
  // control with no effect, which reads as something being broken.
  if n > 1 {
    imgui.SetNextItemWidth(px(110))
    if imgui.BeginCombo(fmt.ctprintf("##cm%s", id), condition.match_any ? "any of" : "all of") {
      if imgui.Selectable("all of", !condition.match_any) {
        ed_snapshot(ed)
        condition.match_any = false
        if s != nil {
          ed_relabel(s)
        }
        ed.dirty = true
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip("Every row has to hold.")
      }
      if imgui.Selectable("any of", condition.match_any) {
        ed_snapshot(ed)
        condition.match_any = true
        if s != nil {
          ed_relabel(s)
        }
        ed.dirty = true
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip("One row holding is enough.")
      }
      imgui.EndCombo()
    }
  }

  drop := -1
  for i in 0 ..< n {
    imgui.PushIDInt(i32(i))
    if n > 1 {
      if imgui.SmallButton("x") {
        drop = i
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip("Remove this condition")
      }
      imgui.SameLine(0, px(6))
    }
    lo := i * 2
    ed_condition_row_editor(ed, s, condition_row_ptr(condition, i), f, fmt.ctprintf("%s%d", id, i), lo + 1 < len(text_buffers) ? text_buffers[lo:lo + 2] : nil)
    imgui.PopID()
  }
  if drop >= 0 {
    ed_snapshot(ed)
    condition_remove_row(condition, drop)
    if s != nil {
      ed_relabel(s)
    }
    ed.options_revision += 1 // the rows shifted under the buffers - reseed them
    ed.dirty = true
  }
  if n < SCRIPT_MAX_CONDITION_ROWS {
    if imgui.SmallButton(fmt.ctprintf("+ add condition##%s", id)) {
      ed_snapshot(ed)
      condition_add_row(condition, Script_Event{kind = .Always})
      if s != nil {
        ed_relabel(s)
      }
      ed.options_revision += 1
      ed.dirty = true
    }
    if imgui.IsItemHovered() {
      imgui.SetTooltip("Add another event to this test. Up to %d.", i32(SCRIPT_MAX_CONDITION_ROWS))
    }
  }
}

@(private = "file")
ed_condition_row_editor :: proc(ed: ^Gui_Editor, s: ^Script_Step, event: ^Script_Event, f: ^Gui_Frame, id: cstring, text_buffers: [][ED_TEXT_BUFFER_SIZE]u8) {
  def := event_def(event.kind)
  negated := event.negate
  if imgui.Checkbox(fmt.ctprintf("not##%s", id), &negated) {
    event.negate = negated
    if s != nil {
      ed_relabel(s)
    }
    ed.dirty = true
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Invert it. The negation lives on the event, so it works the same in every slot it can appear.")
  }
  imgui.SameLine(0, px(8))
  imgui.SetNextItemWidth(-px(CARD_PAD)) // see the note on the action combo about the right margin
  if imgui.BeginCombo(fmt.ctprintf("##ev%s", id), def == nil ? "(pick an event)" : ed_def_label(def.title, def.name)) {
    for def in EVENTS {
      if def.not_built { // see the action combo above - only "no code behind it" is unpickable
        imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.7))
        imgui.TextUnformatted(fmt.ctprintf("[xx] %s", ed_def_label(def.title, def.name)))
        imgui.PopStyleColor(1)
        if imgui.IsItemHovered() {
          imgui.SetTooltip("%s", fmt.ctprintf("%s\n\nNot built yet: %s", def.blurb, def.not_built_why))
        }
        continue
      }
      usable := f.event_usable[def.kind]
      if !usable {
        imgui.PushStyleColorImVec4(.Text, tint(COL_TEXT_DIM, 0.8))
      }
      if imgui.Selectable(fmt.ctprintf("%s##%s", ed_def_label(def.title, def.name), id), def.kind == event.kind) {
        ed_set_event_kind(ed, s, event, def.kind)
      }
      if !usable {
        imgui.PopStyleColor(1)
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip(
          "%s",
          usable \
          ? fmt.ctprintf("%s", def.blurb) \
          : fmt.ctprintf("%s\n\nCannot RUN yet: %s", def.blurb, f.event_why_not[def.kind]),
        )
      }
    }
    imgui.EndCombo()
  }
  if def == nil {
    return
  }
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextWrapped("%s", fmt.ctprintf("%s", def.blurb))
  imgui.PopStyleColor(1)
  ed_params(ed, s, id, def.params, &event.nums, &event.strs, text_buffers, f)
}

// ONE renderer for every block's arguments, driven by its []Param_Spec. That is what makes adding a
// block to script_blocks.odin the whole change: the catalog row teaches the parser, the printer, the
// availability gate AND this editor about it at once, with no per-block UI code anywhere.
//
// param_slot decides which storage slot each argument lands in - the same derivation the file format
// uses, so what you edit here is what gets written and what the block reads.
@(private = "file")
ed_params :: proc(
  ed: ^Gui_Editor,
  s: ^Script_Step, // nil for a payload that is not a node's (the document's trigger)
  id: cstring,
  spec: []Param_Spec,
  nums: ^[4]f64,
  strs: ^[2]string,
  text_buffers: [][ED_TEXT_BUFFER_SIZE]u8, // exactly the two text buffers this payload's string arguments edit through
  f: ^Gui_Frame,
) {
  // One undo entry per EDITING SESSION of a field, not per value change: a DragFloat fires on every
  // pixel of mouse movement, and thirty snapshots for one drag would bury the edit before it under
  // thirty Ctrl+Z presses. IsItemActivated is the "you started editing this" edge - it needs a widget
  // to be submitted first, hence the check after each one rather than before.
  snap_on_edit_start :: proc(ed: ^Gui_Editor) {
    if imgui.IsItemActivated() {
      ed_snapshot(ed)
    }
  }
  // The label is the catalog's TITLE, not its identifier. The identifier is still reachable - it is in
  // the tooltip, next to the description - because it is what you type at the REPL and what the .bhv
  // file says, and a panel that hid it would leave you unable to connect the two.
  help_tip :: proc(p: Param_Spec, title: string) {
    if !imgui.IsItemHovered() {
      return
    }
    if p.help == "" {
      imgui.SetTooltip("%s", fmt.ctprintf("%s  (%s)", title, p.name))
      return
    }
    imgui.SetTooltip("%s", fmt.ctprintf("%s  (%s)\n\n%s", title, p.name, p.help))
  }

  // ONE density, and it is the compact one: a modest field with its title beside it and the catalog's
  // help on the hover. There used to be a second - title on its own line, full-width field, help
  // spelled out underneath - for a panel that WAS the thing you were reading. The rule cards are that
  // thing now, and a card whose every argument carried a paragraph is precisely the wall of text they
  // were built to replace, so the verbose form went rather than moved.
  fieldw := px(150)

  for p, i in spec {
    slot := param_slot(spec, i)
    title := param_title(p)
    label := fmt.ctprintf("%s##%s%d", title, id, i)
    changed := false
    // An optional argument still at its default is not empty, it is DEFERRING - to the configured
    // attack_range, to "any monster". Drawing it dim says that, where a black 0 would read as a
    // decision somebody made.
    defaulted := param_is_default(spec, i, nums^, strs^)
    if defaulted {
      imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    }
    switch p.kind {
    case .Num:
      // A 0/1 flag is a number to the parser and to the file, but nobody wants to drag a float to set
      // one. The widget is a checkbox; the storage is untouched.
      if p.unit == "bool" {
        on := nums[slot] != 0
        if imgui.Checkbox(label, &on) {
          nums[slot] = on ? 1 : 0
          changed = true
        }
        snap_on_edit_start(ed)
        help_tip(p, title)
      } else {
        val := f32(nums[slot])
        imgui.SetNextItemWidth(fieldw)
        if imgui.DragFloat(label, &val, 0.25, f32(p.min_value), f32(p.max_value), "%.2f") {
          nums[slot] = f64(val)
          changed = true
        }
        snap_on_edit_start(ed)
        help_tip(p, title)
      }
    case .Duration:
      // No unit in the format string: Duration is not always seconds (elapsed takes MINUTES), and the
      // parameter's own title is what says which. Stamping " s" on it would have been a confident lie.
      val := f32(nums[slot])
      imgui.SetNextItemWidth(fieldw)
      if imgui.DragFloat(label, &val, 0.05, f32(p.min_value), f32(p.max_value), "%.3f") {
        nums[slot] = f64(max(0, val))
        changed = true
      }
      snap_on_edit_start(ed)
      help_tip(p, title)
    case .Percent:
      val := f32(nums[slot])
      imgui.SetNextItemWidth(fieldw)
      if imgui.SliderFloat(label, &val, 0, 100, "%.0f%%") {
        nums[slot] = f64(val)
        changed = true
      }
      snap_on_edit_start(ed)
      help_tip(p, title)
    case .Coord:
      // `unit == "rel"` marks the Coord as an OFFSET rather than a place (walk_by, jump_by). Two things
      // change: the axes are signed, and there is NO "Here" button - pasting your absolute world position
      // into a field that means "how far from here" is the one answer that is always wrong.
      relative := p.unit == "rel"
      _, expression_slot := param_slots(spec, i)
      field_id := fmt.ctprintf("%s%d", id, i)
      expression_hash := suggest_id_hash(field_id)
      // Two states, one of them derived: a Coord IS an expression when it holds one. The latch only
      // exists to hold the empty case open - the frame between clicking @ and typing a name, where
      // there is nothing in the data to say which form you asked for.
      as_expression := strs[expression_slot] != "" || ed.coord_expression_field == expression_hash
      if imgui.SmallButton(fmt.ctprintf("%s##%dat", as_expression ? "1,2" : "@", i)) {
        ed_snapshot(ed)
        if as_expression {
          delete(strs[expression_slot])
          strs[expression_slot] = strings.clone("")
          ed.coord_expression_field = 0
        } else {
          ed.coord_expression_field = expression_hash
        }
        ed.options_revision += 1 // the slot's text changed under the buffers - reseed them
        changed = true
        as_expression = !as_expression
      }
      if imgui.IsItemHovered() {
        imgui.SetTooltip(
          "%s",
          as_expression \
          ? "Back to typing the numbers." \
          : "Use a variable instead - @spot, set by a 'Remember this spot' block or by `var spot 6800,3300`. A chart written this way works wherever you start it.",
        )
      }
      imgui.SameLine(0, px(6))
      if as_expression {
        if slot >= 0 && expression_slot < len(text_buffers) {
          // The corpus is every variable the chart sets, not only the ones that look like positions:
          // a name may be copied from another variable or written by the REPL, so deciding statically
          // which ones "are" positions would leave out the interesting cases and buy nothing - a
          // suggestion you do not want costs one glance.
          names := chart_variable_names(&ed.doc)
          referenced := make([]string, len(names), context.temp_allocator)
          for n, k in names {
            referenced[k] = fmt.tprintf("@%s", n)
          }
          if ed_suggest_field(
            ed,
            field_id,
            label,
            &strs[expression_slot],
            text_buffers[expression_slot][:],
            .Str,
            nil,
            "@spot",
            px(200),
            f,
            referenced,
          ) {
            changed = true
          }
          snap_on_edit_start(ed)
          help_tip(p, title)
        }
        imgui.SameLine(0, px(8))
        imgui.TextUnformatted(fmt.ctprintf("%s", title))
        help_tip(p, title)
        break
      }
      x := f32(nums[slot])
      z := f32(nums[slot + 1])
      imgui.SetNextItemWidth(px(90))
      if imgui.DragFloat(fmt.ctprintf("##%s%dx", id, i), &x, 0.5, 0, 0, relative ? "dx %+.1f" : "x %.1f") {
        nums[slot] = f64(x)
        changed = true
      }
      snap_on_edit_start(ed)
      help_tip(p, title)
      imgui.SameLine(0, px(6))
      imgui.SetNextItemWidth(px(90))
      if imgui.DragFloat(fmt.ctprintf("##%s%dz", id, i), &z, 0.5, 0, 0, relative ? "dz %+.1f" : "z %.1f") {
        nums[slot + 1] = f64(z)
        changed = true
      }
      snap_on_edit_start(ed)
      help_tip(p, title)
      if relative {
        imgui.SameLine(0, px(6))
        if imgui.Button(fmt.ctprintf("0,0##%s%d", id, i), {px(52), 0}) {
          nums[slot], nums[slot + 1] = 0, 0
          changed = true
        }
        if imgui.IsItemHovered() {
          imgui.SetTooltip("Back to no offset. An offset of 0,0 means \"walk to where you already are\", i.e. nowhere.")
        }
      } else {
        imgui.SameLine(0, px(6))
        if !f.player_have {
          imgui.BeginDisabled()
        }
        if imgui.Button(fmt.ctprintf("Here##%s%d", id, i), {px(64), 0}) {
          nums[slot] = f64(f.player_pos[0])
          nums[slot + 1] = f64(f.player_pos[2])
          changed = true
        }
        if !f.player_have {
          imgui.EndDisabled()
        }
        if imgui.IsItemHovered() {
          imgui.SetTooltip(
            "%s",
            f.player_have \
            ? fmt.ctprintf("Use where you are standing now (%.1f, %.1f)", f.player_pos[0], f.player_pos[2]) \
            : "Needs a live position - attach and run setup first",
          )
        }
      }
      imgui.SameLine(0, px(8))
      imgui.TextUnformatted(fmt.ctprintf("%s", title))
      help_tip(p, title)
    case .Str:
      if slot >= 0 && slot < len(text_buffers) {
        imgui.SetNextItemWidth(px(200))
        if imgui.InputTextWithHint(label, "", cstring(raw_data(text_buffers[slot][:])), len(text_buffers[slot])) {
          delete(strs[slot])
          strs[slot] = strings.clone(panel_buf_str(text_buffers[slot][:]))
          changed = true
        }
        snap_on_edit_start(ed)
        help_tip(p, title)
      }
    case .Names, .Mob, .Key, .Var_Name, .Choice, .Chart_Name, .Interaction_Name:
      // Everything the catalog says something about the SHAPE of. Storage is identical to .Str - one
      // string slot - and so is the file; the kind only decides what gets offered while you type.
      if slot >= 0 && slot < len(text_buffers) {
        hint: cstring = ""
        switch p.kind {
        case .Names:
          hint = "blank = any monster"
        case .Mob:
          hint = "monster name"
        case .Key:
          hint = "F1, 1, space, w ..."
        case .Var_Name:
          hint = "name, not @name"
        case .Chart_Name:
          hint = "one of your blocks"
        case .Interaction_Name:
          hint = "a recorded NPC interaction"
        case .Choice, .Str, .Num, .Duration, .Percent, .Coord:
        }
        if ed_suggest_field(
          ed,
          fmt.ctprintf("%s%d", id, i),
          label,
          &strs[slot],
          text_buffers[slot][:],
          p.kind,
          p.choices,
          hint,
          px(200),
          f,
        ) {
          changed = true
        }
        snap_on_edit_start(ed)
        help_tip(p, title)
      }
    }
    if defaulted {
      imgui.PopStyleColor(1)
    }
    if changed {
      if s != nil {
        ed_relabel(s)
      }
      ed.dirty = true
    }
  }
}

// A RULE'S WHEN gets a window of its own, seeded into the same condition slots a step's condition uses
// - so a condition editor can be handed either one without knowing which it got.
@(private = "file")
ed_seed_condition_text_buffers :: proc(text_buffers: [][ED_TEXT_BUFFER_SIZE]u8, condition: Script_Condition) {
  if len(text_buffers) < ED_TEXT_BUFFERS_PER_STEP {
    return
  }
  for i in 0 ..< SCRIPT_MAX_CONDITION_ROWS {
    cs := i < condition_row_count(condition) ? condition_row(condition, i).strs : [2]string{}
    panel_buf_set(text_buffers[ED_TEXT_CONDITION + i * 2 + 0][:], cs[0])
    panel_buf_set(text_buffers[ED_TEXT_CONDITION + i * 2 + 1][:], cs[1])
  }
}

// One step's owned strings into one ED_TEXT_BUFFERS_PER_STEP-sized window: the action's two strings
// first, then the condition's rows, then the until's - the layout ED_TEXT_CONDITION / ED_TEXT_UNTIL
// name, and the one place it is written down.
@(private = "file")
ed_seed_step_text_buffers :: proc(text_buffers: [][ED_TEXT_BUFFER_SIZE]u8, s: Script_Step) {
  if len(text_buffers) < ED_TEXT_BUFFERS_PER_STEP {
    return
  }
  panel_buf_set(text_buffers[0][:], s.action.strs[0])
  panel_buf_set(text_buffers[1][:], s.action.strs[1])
  for i in 0 ..< SCRIPT_MAX_CONDITION_ROWS {
    cs := i < condition_row_count(s.condition) ? condition_row(s.condition, i).strs : [2]string{}
    us := i < condition_row_count(s.until) ? condition_row(s.until, i).strs : [2]string{}
    panel_buf_set(text_buffers[ED_TEXT_CONDITION + i * 2][:], cs[0])
    panel_buf_set(text_buffers[ED_TEXT_CONDITION + i * 2 + 1][:], cs[1])
    panel_buf_set(text_buffers[ED_TEXT_UNTIL + i * 2][:], us[0])
    panel_buf_set(text_buffers[ED_TEXT_UNTIL + i * 2 + 1][:], us[1])
  }
}


// --- problems ----------------------------------------------------------------------------------------
//
// The static half of "what is wrong with this behaviour" (script_lint.odin has the analysis; this only
// renders it). Every row is a BUTTON that scrolls the list to the row it is about, because a problem
// you then have to go and find is most of the work still left.
//
// Notes are hidden behind a checkbox. They are true and legitimate - the last rung of a ladder has
// nowhere to fall back to, a held key is released when the run ends - and a list where the four things
// that matter sit among fifteen that do not is a list that gets skimmed.

@(private = "file")
gui_ed_problems :: proc(ed: ^Gui_Editor, problems: []Chart_Problem) {
  errors := script_lint_count(problems, .Error)
  warnings := script_lint_count(problems, .Warning)
  notes := script_lint_count(problems, .Note)

  if errors + warnings == 0 {
    imgui.PushStyleColorImVec4(.Text, COL_OK)
    imgui.TextUnformatted("Nothing wrong with this chart.")
    imgui.PopStyleColor(1)
  } else {
    imgui.PushStyleColorImVec4(.Text, errors > 0 ? COL_BAD : COL_WARN)
    imgui.TextUnformatted(fmt.ctprintf("%d error(s), %d warning(s)", errors, warnings))
    imgui.PopStyleColor(1)
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextWrapped("An ERROR means the chart will not do what it looks like it does. A warning means it probably will not do what you meant.")
    imgui.PopStyleColor(1)
  }
  if notes > 0 {
    imgui.Checkbox(fmt.ctprintf("show %d note(s)", notes), &ed.show_notes)
    if imgui.IsItemHovered() {
      imgui.SetTooltip("Things that are true and legitimate, but easy to have not meant - an unwired fail port, a coin flip with no wait in front of it.")
    }
  }
  imgui.Separator()

  shown := 0
  for level in Chart_Problem_Level {
    if level == .Note && !ed.show_notes {
      continue
    }
    for p in problems {
      if p.level != level {
        continue
      }
      shown += 1
      imgui.PushIDInt(i32(shown))
      col := COL_WARN
      switch p.level {
      case .Error:
        col = COL_BAD
      case .Warning:
        col = COL_WARN
      case .Note:
        col = COL_TEXT_DIM
      }
      // The node chip and the text are one clickable row. SmallButton for the chip so the id is obvious
      // and the hit area is the thing you aim at; the sentence beside it is the payload.
      if p.node != 0 {
        imgui.PushStyleColorImVec4(.Text, col)
        if imgui.SmallButton(fmt.ctprintf("#%d", u32(p.node))) {
          ed_go_to(ed, p.node)
        }
        imgui.PopStyleColor(1)
        if imgui.IsItemHovered() {
          imgui.SetTooltip("Go to this node")
        }
        imgui.SameLine(0, px(6))
      } else {
        imgui.PushStyleColorImVec4(.Text, col)
        imgui.TextUnformatted("chart")
        imgui.PopStyleColor(1)
        imgui.SameLine(0, px(6))
      }
      imgui.PushStyleColorImVec4(.Text, col)
      imgui.TextWrapped("%s", fmt.ctprintf("%s", p.text))
      imgui.PopStyleColor(1)
      if p.hint != "" {
        imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
        imgui.TextWrapped("%s", fmt.ctprintf("      %s", p.hint))
        imgui.PopStyleColor(1)
      }
      imgui.Spacing()
      imgui.PopID()
    }
  }
}

// --- the run log -------------------------------------------------------------------------------------
//
// What the machine actually DID, newest last, read out of the session's trace ring (script.odin). The
// gap this closes: every one of these lines already went to the console, and the console is not where
// somebody working in a node editor is looking - so a chart that died on its second node with a printed
// reason looked, from in here, like a chart that never started.
//
// Rows are clickable and scroll the list to their row, the same as a problem row: the two panels
// answer "what is wrong" and "what happened", and both answers are about a place on the graph.

@(private = "file")
gui_ed_trace :: proc(ps: ^Panel_State, ed: ^Gui_Editor, f: ^Gui_Frame) {
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  if f.trace_count == 0 {
    imgui.TextUnformatted("Run log - empty. Press play, or step, and every block the chart executes appears here.")
  } else {
    imgui.TextUnformatted(fmt.ctprintf("Run log - last %d of %d ('script trace' prints the lot)", f.trace_count, f.trace_total))
  }
  imgui.PopStyleColor(1)
  imgui.SameLine(0, px(12))
  imgui.Checkbox("follow", &ed.trace_follow)
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Keep the newest row in view. Turn it off to scroll back without being yanked forward.")
  }
  // ENQUEUED, not a direct wipe: the ring lives on Session and the watcher thread writes it, so the draw
  // phase clearing it in place would be a write from the wrong side of exec_mutex.
  imgui.SameLine(0, px(12))
  no_rows := f.trace_count == 0
  if no_rows {
    imgui.BeginDisabled()
  }
  if imgui.SmallButton("clear") {
    panel_enqueue(ps, "script trace clear")
  }
  if no_rows {
    imgui.EndDisabled()
  }
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Empty the log. Starting a run clears it anyway - this is for reading one run's worth without the last one above it.")
  }
  imgui.Separator()

  if imgui.BeginChild("##tracerows", {0, 0}) {
    // Relative to the FIRST row shown: what you read off a log is how long the chart sat somewhere, and
    // absolute stamps on a run that started an hour ago are unreadable.
    base := f.trace_count > 0 ? f.trace[0].at : i64(0)
    for i in 0 ..< f.trace_count {
      r := &f.trace[i]
      col := COL_TEXT
      switch r.level {
      case .Step:
        col = tint(COL_TEXT, 0.85)
      case .Note:
        col = COL_ACCENT
      case .Warn:
        col = COL_WARN
      case .Error:
        col = COL_BAD
      }
      imgui.PushIDInt(i32(i))
      imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
      // Space flag: Odin pads a number with '0' without it, so 1.5s rendered as "0001.50s".
      imgui.TextUnformatted(fmt.ctprintf("% 7.2fs", f64(r.at - base) / 1e9))
      imgui.PopStyleColor(1)
      imgui.SameLine(0, px(8))
      if r.node != 0 {
        imgui.PushStyleColorImVec4(.Text, tint(col, 0.8))
        if imgui.SmallButton(fmt.ctprintf("#%d", u32(r.node))) {
          ed_go_to(ed, r.node)
        }
        imgui.PopStyleColor(1)
      } else {
        imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
        imgui.TextUnformatted("  --  ")
        imgui.PopStyleColor(1)
      }
      imgui.SameLine(0, px(8))
      imgui.PushStyleColorImVec4(.Text, col)
      imgui.TextUnformatted(fmt.ctprintf("%s", script_trace_text(r)))
      imgui.PopStyleColor(1)
      imgui.PopID()
    }
    if ed.trace_follow {
      imgui.SetScrollHereY(1.0)
    }
  }
  imgui.EndChild()
}


// --- finding a row ------------------------------------------------------------------------------------

// Scroll to the row for <id>. On a canvas this panned and centred a viewport; in a list it is a scroll,
// which is the whole of what "go to that node" ever meant to the trace strip and the Problems tab -
// both of which already addressed rows by Node_Id and never by position.
ed_go_to :: proc(ed: ^Gui_Editor, id: Node_Id) {
  ed.scroll_to = id
}
