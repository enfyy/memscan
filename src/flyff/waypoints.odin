package flyff

import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"
import "core:strings"

// ===========================================================================
// Waypoint sets: an ordered list of named map positions, drawn as flags on the radar and importable
// into a behaviour chart as a chain of walk_to nodes.
//
// WHY IT EXISTS: `walk_to` has always taken a coordinate, but the only ways to get one into a chart
// were to type it or to stand on the spot and press Here. Authoring a route therefore meant walking
// the whole route in game, adding a node at every stop, and copying numbers by hand. The radar
// already draws the map; the route belongs on it.
//
// ORDER IS ARRAY POSITION. A waypoint carries no index field, and that is the whole reason this file
// is small: "set the index" is a move within the array, "delete" is ordered_remove, and the gap the
// user was promised would close closes because there was never an index to leave behind. Everything
// displayed is 1-based; everything stored is 0-based.
//
// Y IS NOT STORED. position_text (script_blocks.odin) drops it for the same reason: act_walk_common
// takes Y from the live player position when the block runs, and the client re-derives ground height
// from the heightmap. A stored Y would only be a stale number to be wrong about later.
//
// Authoring: the radar flag editor (mode W, radar.odin) or the walk-and-place text commands here
// (`waypoints add` at the player's feet, or explicit world coords). Serialized to
// <exe-dir>/waypoints/<name>.waypoints, one file per named set, exactly like fences.
// ===========================================================================

WAYPOINT_EXT :: ".waypoints"

// Undo depth. Same number as the chart editor's ED_UNDO_MAX, and for the same reason: a set is a
// handful of positions and names, so a whole-set clone is far cheaper than being clever.
WAYPOINT_UNDO_MAX :: 32

// How you get to a stop. Walk is 0 on purpose: a zeroed Waypoint, and therefore every waypoint in
// every file written before this field existed, is a plain walk.
Waypoint_Move :: enum u8 {
  Walk,
  Jump,
}

Waypoint :: struct {
  position: [2]f32, // world (x, z)
  name:     string, // owned; "" means unnamed - waypoint_label falls back to the ordinal
  move:     Waypoint_Move,
  // Seconds to stand still on arrival before walking on. 0 is the old behaviour.
  //
  // This is the answer to "the scan needs longer here", and it is a better one than walking a small
  // circle: the rule list is re-read every tick while a step runs, so a monster appearing during a
  // dwell interrupts it on that tick, where re-walking a pocket has you moving when you wanted to be
  // looking. Section repeats exist too - see Route_Section - but reach for this first.
  dwell:    f32,
  section:  string, // owned; "" = not in a section
}

// A named run of consecutive stops, and how many times the route walks it before carrying on.
//
// MEMBERSHIP LIVES ON THE STOP (Waypoint.section), not as an index range here. Order is array position
// in this file by design - so that an insert or a move leaves nothing to renumber - and a range would
// be exactly the stale index that principle exists to avoid. A section is therefore "the maximal run
// of consecutive stops sharing a name", and if a reorder splits one into two runs, each run is walked
// and the repeat applies to each. That is a consequence worth knowing rather than a bug worth
// preventing: the stops are still all walked, in the order you put them in.
//
// Only a section with a repeat above 1 needs a row here. No row means once through.
Route_Section :: struct {
  name:   string, // owned
  repeat: int,
}

Waypoint_Set :: struct {
  name:      string, // owned; the file basename, "" until saved or loaded
  map_id:    u32, // CWorld::m_dwWorldID the positions were recorded on
  map_known: bool, // false when landwidth_off is unpinned - then map_id means nothing and is not shown
  waypoints: [dynamic]Waypoint,
  sections:  [dynamic]Route_Section,
  // Walk it once through and stop, rather than round and round. A dungeon run is `once`.
  //
  // SPELLED AS THE EXCEPTION, not as `loop: bool`, and that is the whole reason it is safe. Looping is
  // what every route did before this field existed and what the live editing set (a zero value on
  // Session, never constructed anywhere) has to keep doing - so the default has to be the zero value.
  // As `loop` it would have needed setting at every construction site, in waypoint_set_reset, and
  // before parsing rather than after, and missing one of those turns every saved route into a
  // one-shot. The UI still says "Loop the route" and binds to !once.
  once:      bool,
}

// How many times the run walks <section> before moving on. Missing, blank or malformed all mean once.
waypoint_section_repeat :: proc(set: Waypoint_Set, section: string) -> int {
  if section == "" {
    return 1
  }
  for s in set.sections {
    if s.name == section {
      return max(1, s.repeat)
    }
  }
  return 1
}

// Set (or, with count <= 1, clear) a section's repeat. Returns false when no stop is in that section -
// a repeat on a section that does not exist is a typo, not a setting.
waypoint_section_set_repeat :: proc(set: ^Waypoint_Set, section: string, count: int) -> bool {
  if section == "" {
    return false
  }
  member := false
  for point in set.waypoints {
    if point.section == section {
      member = true
      break
    }
  }
  if !member {
    return false
  }
  for &s, i in set.sections {
    if s.name == section {
      if count <= 1 {
        delete(s.name)
        ordered_remove(&set.sections, i)
      } else {
        s.repeat = count
      }
      return true
    }
  }
  if count > 1 {
    append(&set.sections, Route_Section{name = strings.clone(section), repeat = count})
  }
  return true
}

// The first stop of the RUN that <index> sits in - the one a repeat rewinds to. A run is bounded by
// the first neighbour with a different section name, which is what makes a split section two runs.
waypoint_section_start :: proc(set: Waypoint_Set, index: int) -> int {
  if !waypoint_index_ok(set, index) {
    return index
  }
  section := set.waypoints[index].section
  first := index
  for first > 0 && set.waypoints[first - 1].section == section {
    first -= 1
  }
  return first
}

// THE STOP A NAME REFERS TO: a stop called <name>, or the first stop of a SECTION called <name>.
//
// One lookup for both because that is how a route reads to the person writing a rule - "go back to
// Water" means the Water pocket whether Water is the name they gave the first stop of it or the name
// they gave the whole run of them. A stop name wins, being the more specific of the two; on the routes
// that name both the same thing (NewWilds does - its `Water` stop is also the head of its `Water`
// section) the two answers are the same index anyway.
//
// Pure, for the same reason waypoint_route_advance is: script_selftest drives it over a synthetic set.
waypoint_find :: proc(set: Waypoint_Set, name: string) -> (index: int, ok: bool) {
  if name == "" {
    return 0, false
  }
  for point, i in set.waypoints {
    if point.name == name {
      return i, true
    }
  }
  for point, i in set.waypoints {
    if point.section == name {
      // The head of the RUN, not of the first stop that happens to carry the name - a section split in
      // two by a reorder is two runs, and this is walking into the first of them.
      return waypoint_section_start(set, i), true
    }
  }
  return 0, false
}

// WHERE THE PATROL CURSOR GOES NEXT, and the whole of the route's control flow.
//
// Pure arithmetic over the set - no session, no clock, no game - which is deliberate: this is the part
// most likely to be subtly wrong, and being a pure proc is what lets script_selftest drive it directly
// over a synthetic set instead of asking somebody to watch a character walk.
//
// <pass> is how many times the current section has already been walked. `done` means a non-looping
// route has just run off the end; the caller latches it and fails the block from then on.
waypoint_route_advance :: proc(set: Waypoint_Set, stop, pass: int) -> (next_stop, next_pass: int, done: bool) {
  count := len(set.waypoints)
  if count == 0 {
    return 0, 0, true
  }
  here := clamp(stop, 0, count - 1)
  next_stop = here + 1
  next_pass = pass

  // Leaving a section? Only then does a repeat mean anything - inside one, the cursor just walks on.
  section := set.waypoints[here].section
  leaving := section != "" && (next_stop >= count || set.waypoints[next_stop].section != section)
  if leaving {
    if pass + 1 < waypoint_section_repeat(set, section) {
      return waypoint_section_start(set, here), pass + 1, false
    }
    next_pass = 0
  }

  if next_stop >= count {
    if !set.once {
      return 0, next_pass, false
    }
    // Park on the last stop rather than past it: `done` is what the caller acts on, and an index that
    // is out of range would be a second thing to remember to guard.
    return count - 1, next_pass, true
  }
  return next_stop, next_pass, false
}

// WHERE THE PATROL CURSOR SHOULD PICK THE ROUTE BACK UP after something dragged the character off it.
//
// The stop the cursor is holding is the one that was OWED when a monster interrupted, and walking back
// to it is the single most obstacle-prone thing a route behaviour does: the fight has usually carried
// you past it, or around the very prop the return line goes through. For a farming LOOP that walk is
// also pointless - the stops are there to sweep ground, not to be visited in order - so this hands back
// the stop that is actually nearest from where the fight left you.
//
// FORWARD ONLY, AND NOT FAR. The candidates are the owed stop and the next <lookahead> after it, walked
// with waypoint_route_advance so sections, repeats and `once` all mean here exactly what they mean
// everywhere else. Never backwards, because a monster chased behind you would otherwise rewind the
// cursor, and the next one would rewind it again - a loop that never advances. Never further than the
// look-ahead, because "nearest stop anywhere on the route" would let one long chase skip most of a lap.
//
// THE LAP BOUNDARY COUNTS AS BACKWARDS, which is the part that is easy to miss: on a short loop the
// walk comes back round to a stop you have already passed within a few hops, and "the nearest stop
// ahead" would then happily be the one behind you, reached the long way. So the candidate walk stops
// the moment the cursor would go anywhere at or before where it started. A section rewinding for its
// next pass ends it for the same reason - skipping into a repeat would quietly cost the route a pass.
//
// A GAIN IS REQUIRED. Switching costs the ordering the route was drawn in, so it has to buy something:
// the nearest candidate must beat the owed stop by <gain> units or the cursor does not move. That is
// what keeps a route walked normally - where the next stop IS the nearest one - from quietly skipping
// stops whenever two of them happen to sit near each other.
//
// Pure, like waypoint_route_advance and for the same reason: the selftest drives it over a synthetic
// set rather than asking somebody to watch a character walk.
waypoint_route_rejoin :: proc(
  set: Waypoint_Set,
  stop, pass: int,
  pos: [2]f32,
  lookahead: int,
  gain: f32,
) -> (
  next_stop, next_pass: int,
) {
  count := len(set.waypoints)
  if count == 0 {
    return stop, pass
  }
  flat_distance :: proc(a, b: [2]f32) -> f32 {
    dx, dz := a[0] - b[0], a[1] - b[1]
    return math.sqrt(dx * dx + dz * dz)
  }
  here := clamp(stop, 0, count - 1)
  owed := flat_distance(set.waypoints[here].position, pos)
  best_stop, best_pass, best := here, pass, owed
  cursor, cursor_pass := here, pass
  for _ in 0 ..< lookahead {
    next, next_p, done := waypoint_route_advance(set, cursor, cursor_pass)
    if done {
      break // a `once` route has run out of route - there is nothing further to rejoin at
    }
    if next <= here {
      break // wrapped past the end, or a section rewound - either way that is not ahead of us
    }
    cursor, cursor_pass = next, next_p
    if d := flat_distance(set.waypoints[cursor].position, pos); d < best {
      best_stop, best_pass, best = cursor, cursor_pass, d
    }
  }
  if best > owed - gain {
    return here, pass // nothing worth breaking the route's order for
  }
  return best_stop, best_pass
}

// ===========================================================================
// Lifetime
// ===========================================================================

waypoint_set_clone :: proc(set: Waypoint_Set) -> (out: Waypoint_Set) {
  out = set
  out.name = set.name == "" ? "" : strings.clone(set.name)
  out.waypoints = make([dynamic]Waypoint, 0, len(set.waypoints))
  for point in set.waypoints {
    copy_of := point
    copy_of.name = point.name == "" ? "" : strings.clone(point.name)
    copy_of.section = point.section == "" ? "" : strings.clone(point.section)
    append(&out.waypoints, copy_of)
  }
  out.sections = make([dynamic]Route_Section, 0, len(set.sections))
  for s in set.sections {
    append(&out.sections, Route_Section{name = strings.clone(s.name), repeat = s.repeat})
  }
  return
}

waypoint_set_free :: proc(set: ^Waypoint_Set) {
  for point in set.waypoints {
    delete(point.name)
    delete(point.section)
  }
  delete(set.waypoints)
  for s in set.sections {
    delete(s.name)
  }
  delete(set.sections)
  delete(set.name)
  set^ = {}
}

// Empty the set's points but keep its name and map binding - the "clear and draw a new route on the
// same map" case. waypoint_set_free is the one that forgets which set this was.
waypoint_set_reset :: proc(set: ^Waypoint_Set) {
  for point in set.waypoints {
    delete(point.name)
    delete(point.section)
  }
  clear(&set.waypoints)
  for s in set.sections {
    delete(s.name)
  }
  clear(&set.sections)
  set.once = false
}

// Drop any section row whose name no longer belongs to a stop. Called after an edit that can orphan
// one (a rename, a delete) so a repeat cannot linger invisibly and re-apply if the name comes back.
waypoint_sections_prune :: proc(set: ^Waypoint_Set) {
  for i := len(set.sections) - 1; i >= 0; i -= 1 {
    used := false
    for point in set.waypoints {
      if point.section == set.sections[i].name {
        used = true
        break
      }
    }
    if !used {
      delete(set.sections[i].name)
      ordered_remove(&set.sections, i)
    }
  }
}

// Free the live set and both history stacks. Called from on_close alongside fence_destroy.
waypoint_destroy :: proc(session: ^Session) {
  waypoint_history_clear(session)
  delete(session.waypoint_undo)
  delete(session.waypoint_redo)
  session.waypoint_undo = nil
  session.waypoint_redo = nil
  waypoint_set_free(&session.waypoint_set)
}

// ===========================================================================
// Undo / redo
//
// Whole-set snapshots rather than a log of reversible edits, copying the chart editor (ed_snapshot in
// gui_editor.odin). The fence's undo is a bare pop of the last shape, which is enough when the only
// edit is an append; this editor renames and reorders in place, and there is no popping a rename.
// ===========================================================================

waypoint_history_clear :: proc(session: ^Session) {
  for &set in session.waypoint_undo {
    waypoint_set_free(&set)
  }
  clear(&session.waypoint_undo)
  for &set in session.waypoint_redo {
    waypoint_set_free(&set)
  }
  clear(&session.waypoint_redo)
}

// Call BEFORE mutating. Every mutator below takes a `snapshot := true` parameter so a batch edit can
// call this once itself and pass false down - the same convention as ed_add_node / ed_delete_node,
// and what makes one Ctrl+Z undo a whole imported batch instead of one node of it.
waypoint_snapshot :: proc(session: ^Session) {
  append(&session.waypoint_undo, waypoint_set_clone(session.waypoint_set))
  if len(session.waypoint_undo) > WAYPOINT_UNDO_MAX {
    waypoint_set_free(&session.waypoint_undo[0])
    ordered_remove(&session.waypoint_undo, 0)
  }
  for &set in session.waypoint_redo {
    waypoint_set_free(&set)
  }
  clear(&session.waypoint_redo)
}

waypoint_undo :: proc(session: ^Session) -> bool {
  if len(session.waypoint_undo) == 0 {
    return false
  }
  append(&session.waypoint_redo, session.waypoint_set)
  session.waypoint_set = pop(&session.waypoint_undo)
  return true
}

waypoint_redo :: proc(session: ^Session) -> bool {
  if len(session.waypoint_redo) == 0 {
    return false
  }
  append(&session.waypoint_undo, session.waypoint_set)
  session.waypoint_set = pop(&session.waypoint_redo)
  return true
}

// ===========================================================================
// Mutators - the single code path. The radar's flag editor calls these directly (it runs under
// exec_mutex); the CLI calls them; the radar's context menu reaches them THROUGH the CLI, as a
// deferred command, so the menu and the command line can never drift apart.
// ===========================================================================

waypoint_index_ok :: proc(set: Waypoint_Set, index: int) -> bool {
  return index >= 0 && index < len(set.waypoints)
}

// The map the client has us on right now. ok=false when we are detached or worldscan has not pinned
// landwidth_off - then a set simply has no map binding and nothing warns about one.
waypoint_current_map :: proc(session: ^Session) -> (id: u32, ok: bool) {
  if !session.attached {
    return 0, false
  }
  world, _, _, resolved := tc_resolve_anchors(session)
  if !resolved || world == 0 {
    return 0, false
  }
  return world_map_id(session, world)
}

// Stamp the live map onto the set. Only meaningful while it is EMPTY: once it holds positions they
// belong to whatever map they were placed on, and re-stamping would relabel them as somewhere else.
waypoint_bind_map :: proc(session: ^Session) {
  if len(session.waypoint_set.waypoints) > 0 {
    return
  }
  if id, ok := waypoint_current_map(session); ok {
    session.waypoint_set.map_id = id
    session.waypoint_set.map_known = true
  } else {
    session.waypoint_set.map_known = false
  }
}

// Append a waypoint. Returns its 0-based index.
waypoint_place :: proc(session: ^Session, position: [2]f32, name := "", snapshot := true) -> int {
  if snapshot {
    waypoint_snapshot(session)
  }
  waypoint_bind_map(session)
  append(&session.waypoint_set.waypoints, Waypoint{position = position, name = name == "" ? "" : strings.clone(name)})
  return len(session.waypoint_set.waypoints) - 1
}

waypoint_rename :: proc(session: ^Session, index: int, name: string, snapshot := true) -> bool {
  if !waypoint_index_ok(session.waypoint_set, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  point := &session.waypoint_set.waypoints[index]
  delete(point.name)
  point.name = name == "" ? "" : strings.clone(name)
  return true
}

waypoint_reposition :: proc(session: ^Session, index: int, position: [2]f32, snapshot := true) -> bool {
  if !waypoint_index_ok(session.waypoint_set, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  session.waypoint_set.waypoints[index].position = position
  return true
}

// Move a waypoint to a new position in the order. Everything between the two slots shuffles by one,
// so the visible effect is "this one is now Nth" with no gap anywhere - which is the whole promise of
// storing order as array position.
waypoint_move_to_index :: proc(session: ^Session, from: int, to: int, snapshot := true) -> bool {
  set := &session.waypoint_set
  if !waypoint_index_ok(set^, from) || !waypoint_index_ok(set^, to) || from == to {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  moved := set.waypoints[from]
  ordered_remove(&set.waypoints, from)
  inject_at(&set.waypoints, to, moved)
  return true
}

waypoint_delete :: proc(session: ^Session, index: int, snapshot := true) -> bool {
  set := &session.waypoint_set
  if !waypoint_index_ok(set^, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  delete(set.waypoints[index].name)
  delete(set.waypoints[index].section)
  ordered_remove(&set.waypoints, index) // the gap closes here; there is no index field to renumber
  waypoint_sections_prune(set) // that may have been the last stop of a section
  return true
}

// --- per-stop properties ------------------------------------------------------------------------
//
// One mutator each rather than one that takes a field name: they are three different types, and a
// stringly-typed setter would move the type check from the compiler to a runtime error message.

waypoint_set_move :: proc(session: ^Session, index: int, move: Waypoint_Move, snapshot := true) -> bool {
  if !waypoint_index_ok(session.waypoint_set, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  session.waypoint_set.waypoints[index].move = move
  return true
}

waypoint_set_dwell :: proc(session: ^Session, index: int, seconds: f32, snapshot := true) -> bool {
  if !waypoint_index_ok(session.waypoint_set, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  session.waypoint_set.waypoints[index].dwell = max(0, seconds)
  return true
}

waypoint_set_section :: proc(session: ^Session, index: int, section: string, snapshot := true) -> bool {
  set := &session.waypoint_set
  if !waypoint_index_ok(set^, index) {
    return false
  }
  if snapshot {
    waypoint_snapshot(session)
  }
  point := &set.waypoints[index]
  delete(point.section)
  point.section = section == "" ? "" : strings.clone(section)
  waypoint_sections_prune(set) // it may have been the last stop of the section it just left
  return true
}

waypoint_clear :: proc(session: ^Session, snapshot := true) {
  if snapshot {
    waypoint_snapshot(session)
  }
  waypoint_set_reset(&session.waypoint_set)
}

// The nearest waypoint within <radius> world units of (x, z), or ok=false. Ties break toward the
// LATER waypoint: flags stack up as you place them, and the one on top is the one you just dropped.
waypoint_pick_at :: proc(set: Waypoint_Set, x, z: f32, radius: f32) -> (index: int, ok: bool) {
  best := radius * radius
  index = -1
  for point, i in set.waypoints {
    dx := point.position[0] - x
    dz := point.position[1] - z
    d2 := dx * dx + dz * dz
    if d2 <= best {
      best = d2
      index = i
      ok = true
    }
  }
  return
}

// What to call waypoint <index> in prose and on the canvas. An unnamed one is still a place you can
// point at, so it gets an ordinal rather than a blank.
waypoint_label :: proc(set: Waypoint_Set, index: int, allocator := context.temp_allocator) -> string {
  if waypoint_index_ok(set, index) && set.waypoints[index].name != "" {
    return set.waypoints[index].name
  }
  return fmt.aprintf("Waypoint %d", index + 1, allocator = allocator)
}

// ===========================================================================
// Serialization  (<exe-dir>/waypoints/<name>.waypoints, line-based like fences)
// ===========================================================================

waypoint_dir_path :: proc(allocator := context.temp_allocator) -> string {
  exe := os.args[0]
  slash := strings.last_index_any(exe, "\\/")
  dir := slash >= 0 ? exe[:slash] : "."
  return fmt.aprintf("%s/waypoints", dir, allocator = allocator)
}

waypoint_file_path :: proc(name: string, allocator := context.temp_allocator) -> string {
  return fmt.aprintf("%s/%s%s", waypoint_dir_path(allocator), name, WAYPOINT_EXT, allocator = allocator)
}

// A stop's PROPERTIES GO ON THEIR OWN LINES, indented under it, the way a .bhv writes a node's `do`
// and `if`. They cannot share the point line: the name is the rest of that line, so anything after it
// would be swallowed by a route stop called "Water jump dwell 4".
//
// Everything new is written only when it differs from the default, so a plain route's file is byte for
// byte what it was before this existed - which is what makes "did the format change break anything"
// answerable with a diff.
waypoint_serialize :: proc(set: ^Waypoint_Set, b: ^strings.Builder) {
  fmt.sbprintln(b, "# memscan waypoints")
  if set.map_known {
    fmt.sbprintfln(b, "map %d", set.map_id)
  }
  if set.once {
    fmt.sbprintln(b, "once") // absent means it loops; see the note on Waypoint_Set.once
  }
  for s in set.sections {
    if s.repeat > 1 {
      fmt.sbprintfln(b, "section %d %s", s.repeat, s.name) // count first: the name is the rest of the line
    }
  }
  for point in set.waypoints {
    // The name is the REST OF THE LINE, so waypoint names may contain spaces - they become chart
    // section names, and `group Run in a circle` already does. Only the SET name has to survive
    // strings.fields, because only it is also a command argument and a filename.
    if point.name == "" {
      fmt.sbprintfln(b, "point %v %v", point.position[0], point.position[1])
    } else {
      fmt.sbprintfln(b, "point %v %v %s", point.position[0], point.position[1], point.name)
    }
    if point.move == .Jump {
      fmt.sbprintln(b, "  jump")
    }
    if point.dwell > 0 {
      fmt.sbprintfln(b, "  dwell %v", point.dwell)
    }
    if point.section != "" {
      fmt.sbprintfln(b, "  in %s", point.section)
    }
  }
}

@(private = "file")
waypoint_f32 :: proc(s: string) -> f32 {
  v, _ := strconv.parse_f64(s)
  return f32(v)
}

// Everything after the first <count> whitespace-separated tokens, verbatim. strings.fields would
// collapse a name's internal spacing; this keeps "Big  Rock" as it was typed.
@(private = "file")
waypoint_rest_after :: proc(line: string, count: int) -> string {
  rest := line
  for _ in 0 ..< count {
    rest = strings.trim_left_space(rest)
    end := strings.index_any(rest, " \t")
    if end < 0 {
      return ""
    }
    rest = rest[end:]
  }
  return strings.trim_space(rest)
}

// Replace the set's contents from a serialized set. Tolerant: skips malformed lines, like fences.
//
// `jump` / `dwell` / `in` apply to the LAST POINT APPENDED, which is what makes them indented lines
// rather than keys of their own. A file written before they existed simply has none, and a file that
// has them read by a build that does not know them skips them - the switch has always ignored what it
// does not recognise, and that is the whole of the compatibility story in both directions.
waypoint_deserialize :: proc(set: ^Waypoint_Set, content: string) {
  waypoint_set_reset(set)
  set.map_known = false
  set.map_id = 0
  lines := strings.split(content, "\n", context.temp_allocator)
  for raw in lines {
    line := strings.trim_space(raw)
    if line == "" || line[0] == '#' {
      continue
    }
    fields := strings.fields(line, context.temp_allocator)
    if len(fields) == 0 {
      continue
    }
    // The stop the indented lines below belong to. nil until the first `point`, so a stray attribute
    // at the top of a file lands nowhere instead of on waypoints[0].
    last: ^Waypoint
    if n := len(set.waypoints); n > 0 {
      last = &set.waypoints[n - 1]
    }
    switch fields[0] {
    case "map":
      if len(fields) >= 2 {
        if id, ok := strconv.parse_u64(fields[1]); ok {
          set.map_id = u32(id)
          set.map_known = true
        }
      }
    case "once":
      set.once = true
    case "loop":
      // Never written any more, but a file that carries it round-trips rather than silently flipping.
      set.once = len(fields) >= 2 && (fields[1] == "0" || fields[1] == "off" || fields[1] == "false")
    case "section":
      // `section <repeat> <name...>` - the count first so the name can be the rest of the line, the
      // same shape `point` uses for the same reason.
      if len(fields) >= 3 {
        if repeat, ok := strconv.parse_int(fields[1]); ok && repeat > 1 {
          if name := waypoint_rest_after(line, 2); name != "" {
            append(&set.sections, Route_Section{name = strings.clone(name), repeat = repeat})
          }
        }
      }
    case "point":
      if len(fields) >= 3 {
        name := waypoint_rest_after(line, 3)
        append(
          &set.waypoints,
          Waypoint {
            position = {waypoint_f32(fields[1]), waypoint_f32(fields[2])},
            name = name == "" ? "" : strings.clone(name),
          },
        )
      }
    case "jump":
      if last != nil {
        last.move = .Jump
      }
    case "dwell":
      if last != nil && len(fields) >= 2 {
        last.dwell = max(0, waypoint_f32(fields[1]))
      }
    case "in":
      if section := waypoint_rest_after(line, 1); last != nil && section != "" {
        delete(last.section)
        last.section = strings.clone(section)
      }
    }
  }
  // A `section` row naming nothing that exists is a leftover from an edit made outside the editor.
  // Dropping it here means nothing downstream has to wonder whether a repeat applies to anything.
  waypoint_sections_prune(set)
}

waypoint_save :: proc(session: ^Session, name: string) -> bool {
  if !bhv_name_ok(name) {
    fmt.eprintfln("waypoints save: '%s' is not a usable name - %s.", name, BHV_NAME_RULE)
    return false
  }
  dir := waypoint_dir_path()
  os.make_directory(dir) // ignore "already exists"
  b := strings.builder_make(context.temp_allocator)
  waypoint_serialize(&session.waypoint_set, &b)
  path := waypoint_file_path(name)
  if err := os.write_entire_file(path, transmute([]byte)strings.to_string(b)); err != nil {
    fmt.eprintfln("waypoints save: write failed (%v): %s", err, path)
    return false
  }
  delete(session.waypoint_set.name)
  session.waypoint_set.name = strings.clone(name)
  return true
}

// Read a saved set WITHOUT touching the live one - what `list` and the chart import use.
waypoint_read :: proc(name: string) -> (set: Waypoint_Set, ok: bool) {
  path := waypoint_file_path(name)
  data, err := os.read_entire_file(path, context.temp_allocator)
  if err != nil {
    return {}, false
  }
  set.name = strings.clone(name)
  waypoint_deserialize(&set, string(data))
  return set, true
}

waypoint_load :: proc(session: ^Session, name: string) -> bool {
  set, ok := waypoint_read(name)
  if !ok {
    fmt.eprintfln("waypoints load: cannot read %s. 'waypoints list' to see saved sets.", waypoint_file_path(name))
    return false
  }
  waypoint_snapshot(session) // loading over an unsaved route is exactly the mistake undo is for
  waypoint_set_free(&session.waypoint_set)
  session.waypoint_set = set
  return true
}

waypoint_exists :: proc(name: string) -> bool {
  return os.exists(waypoint_file_path(name))
}

// Every saved set, in the order the directory hands them over. Names are TEMP-allocated.
waypoint_list_names :: proc(allocator := context.temp_allocator) -> []string {
  out := make([dynamic]string, allocator)
  infos, err := os.read_all_directory_by_path(waypoint_dir_path(), context.temp_allocator)
  if err != nil {
    return out[:]
  }
  for info in infos {
    if strings.has_suffix(info.name, WAYPOINT_EXT) {
      append(&out, strings.clone(strings.trim_suffix(info.name, WAYPOINT_EXT), allocator))
    }
  }
  return out[:]
}

// ===========================================================================
// Self-test: the route cursor
//
// waypoint_route_advance is the one piece of this feature that is easy to get subtly wrong and
// impossible to eyeball - a repeat that runs one time too few, or a `once` route that reports done on
// every tick instead of once, both look like "the bot is being weird" from the outside. It is a pure
// proc over a synthetic set precisely so it can be proved here, with no client and no walking.
//
// It WALKS the routes rather than checking one step: a cursor bug is almost always about the
// transition between stops, so the test drives the same loop patrol does and records where it went.
// ===========================================================================

// Walk <set> for <steps> hops from stop 0 and return the stops visited, plus where `done` first fired
// (-1 = never). One `pass` counter carried across the walk, exactly as Script_Run carries it.
//
// IT FREEZES ONCE DONE, and that is not the test being lenient - it is the caller's half of the
// contract. `done` cannot be derived from (stop, pass): arriving at the last stop of a repeating
// section for the first time and arriving there having finished look identical, so the LATCH has to
// live on the run. act_patrol_start fails without advancing once run.route_done is set, and this
// mirrors it. Walking past the end here instead would prove a behaviour nothing has.
@(private = "file")
waypoint_walk_for_test :: proc(set: Waypoint_Set, steps: int, allocator := context.temp_allocator) -> (visited: []int, done_at: int) {
  out := make([dynamic]int, allocator)
  stop, pass, done_step := 0, 0, -1
  append(&out, stop)
  for i in 0 ..< steps {
    if done_step >= 0 {
      append(&out, stop) // finished: the cursor does not move again
      continue
    }
    next, next_pass, done := waypoint_route_advance(set, stop, pass)
    if done {
      done_step = i
    }
    stop, pass = next, next_pass
    append(&out, stop)
  }
  return out[:], done_step
}

waypoint_route_selftest :: proc() {
  fmt.println("  --- route cursor ---")
  fails := 0

  // A set built from section names alone: the positions do not matter to the cursor, so giving them
  // real coordinates would only invite the reader to think they did.
  build :: proc(sections: []string, once: bool, repeats: []Route_Section) -> Waypoint_Set {
    set := Waypoint_Set {
      once = once,
    }
    for s in sections {
      append(&set.waypoints, Waypoint{position = {0, 0}, section = strings.clone(s)})
    }
    for r in repeats {
      append(&set.sections, Route_Section{name = strings.clone(r.name), repeat = r.repeat})
    }
    return set
  }
  check :: proc(what: string, got, want: []int, fails: ^int) {
    same := len(got) == len(want)
    if same {
      for v, i in got {
        if v != want[i] {
          same = false
          break
        }
      }
    }
    if !same {
      fmt.eprintfln("  FAIL: %s: went %v, wanted %v", what, got, want)
      fails^ += 1
    }
  }

  // 1. A plain route wraps, and never reports done.
  {
    set := build({"", "", ""}, false, {})
    defer waypoint_set_free(&set)
    visited, done_at := waypoint_walk_for_test(set, 5)
    check("a looping route wraps", visited, {0, 1, 2, 0, 1, 2}, &fails)
    if done_at >= 0 {
      fmt.eprintfln("  FAIL: a looping route reported done at step %d", done_at)
      fails += 1
    }
  }

  // 2. `once` parks on the last stop and reports done EXACTLY once - the caller latches it, so a
  //    second report would be harmless, but a FIRST one that never comes hangs the route forever.
  {
    set := build({"", "", ""}, true, {})
    defer waypoint_set_free(&set)
    visited, done_at := waypoint_walk_for_test(set, 4)
    check("a once route parks on the last stop", visited, {0, 1, 2, 2, 2}, &fails)
    if done_at != 2 {
      fmt.eprintfln("  FAIL: a once route of 3 stops reported done at step %d, wanted 2", done_at)
      fails += 1
    }
  }

  // 3. A section with repeat 3 is walked three times, then left. Stops 1-2 are the section; the walk
  //    is 0, [1,2] x3, 3, and then it wraps.
  {
    set := build({"", "W", "W", ""}, false, {{"W", 3}})
    defer waypoint_set_free(&set)
    visited, _ := waypoint_walk_for_test(set, 9)
    check("a section repeats then carries on", visited, {0, 1, 2, 1, 2, 1, 2, 3, 0, 1}, &fails)
  }

  // 4. A section SPLIT into two runs by a reorder: each run repeats on its own. This is the documented
  //    consequence of membership living on the stop rather than as an index range, and it is here so
  //    that it stays a consequence somebody chose rather than a surprise.
  {
    set := build({"W", "", "W"}, false, {{"W", 2}})
    defer waypoint_set_free(&set)
    visited, _ := waypoint_walk_for_test(set, 6)
    check("a split section repeats each run", visited, {0, 0, 1, 2, 2, 0, 0}, &fails)
  }

  // 5. A repeat on the LAST run of a `once` route still terminates. The dangerous combination: the
  //    rewind and the end-of-route test are in the same proc, and getting their order wrong gives you
  //    a dungeon run that never finishes.
  {
    set := build({"", "W", "W"}, true, {{"W", 2}})
    defer waypoint_set_free(&set)
    visited, done_at := waypoint_walk_for_test(set, 6)
    check("a repeat at the end of a once route terminates", visited, {0, 1, 2, 1, 2, 2, 2}, &fails)
    if done_at != 4 {
      fmt.eprintfln("  FAIL: it reported done at step %d, wanted 4", done_at)
      fails += 1
    }
  }

  // 6. An empty route is done immediately rather than dividing by zero.
  {
    set := Waypoint_Set{}
    defer waypoint_set_free(&set)
    if _, _, done := waypoint_route_advance(set, 0, 0); !done {
      fmt.eprintln("  FAIL: an empty route did not report done")
      fails += 1
    }
  }

  // 7. waypoint_find, which is what `route_goto` resolves its argument with. A stop name beats a
  //    section name, a section resolves to the HEAD OF ITS FIRST RUN (not to the first stop carrying
  //    the name, which for a split section is a different index), and an unknown name is refused
  //    rather than quietly answering 0 - a rewind to the wrong end of the route is the failure this
  //    would otherwise hand you silently.
  {
    set := build({"", "W", "W", "", "W"}, false, {})
    defer waypoint_set_free(&set)
    set.waypoints[3].name = strings.clone("Gate")
    set.waypoints[4].name = strings.clone("W") // a stop NAMED the same as the section, deliberately
    named :: proc(set: Waypoint_Set, name: string) -> int {
      index, ok := waypoint_find(set, name)
      return ok ? index : -1
    }
    check("a stop name resolves to that stop", {named(set, "Gate")}, {3}, &fails)
    check("a stop name beats a section name", {named(set, "W")}, {4}, &fails)
    check("an unknown name is refused", {named(set, "nowhere")}, {-1}, &fails)
    delete(set.waypoints[4].name)
    set.waypoints[4].name = ""
    check("a section resolves to the head of its first run", {named(set, "W")}, {1}, &fails)
  }

  // 8. Rejoining a loop where you are standing, rather than walking back to the stop that was owed.
  //    Eight stops in a straight line 100 units apart, so "which one is nearest" has an answer anybody
  //    can check by reading the coordinates - and enough of them that the look-ahead is a real bound.
  {
    set := build({"", "", "", "", "", "", "", ""}, false, {})
    defer waypoint_set_free(&set)
    for i in 0 ..< len(set.waypoints) {
      set.waypoints[i].position = {f32(i) * 100, 0}
    }
    rejoin :: proc(set: Waypoint_Set, stop: int, x: f32) -> int {
      next, _ := waypoint_route_rejoin(set, stop, 0, {x, 0}, PATROL_REJOIN_LOOKAHEAD, PATROL_REJOIN_GAIN)
      return next
    }
    // The fight ended past stop 1: carry on from 3 rather than walking back down the line.
    check("it rejoins at the nearest stop ahead", {rejoin(set, 1, 310)}, {3}, &fails)
    // Standing where we were going anyway: nothing to gain, so the cursor does not move. This is the
    // case that must hold on every normal leg, or the mode would skip stops for free.
    check("a route walked normally is not re-cursored", {rejoin(set, 2, 190)}, {2}, &fails)
    // BACKWARDS IS NEVER AN ANSWER. Dragged back to stop 0's doorstep while owing 3, the cursor holds -
    // rewinding here is what turns a loop into a character that ping-pongs and never finishes a lap.
    // (Stop 0 is reachable "forward" by wrapping, which is exactly the trap the lap boundary closes.)
    check("it never rewinds the cursor", {rejoin(set, 3, 10)}, {3}, &fails)
    // The look-ahead is a real bound: standing on stop 7 while owing 0, the nearest REACHABLE candidate
    // is 5, not 7. One long chase must not be able to skip most of a lap.
    check("the look-ahead bounds the skip", {rejoin(set, 0, 700)}, {5}, &fails)
    // A `once` route rejoins the same way, but has nowhere to rejoin once it has run out of route.
    set.once = true
    check("a once route still rejoins forward", {rejoin(set, 1, 310)}, {3}, &fails)
    check("a once route does not rejoin past the end", {rejoin(set, 7, 705)}, {7}, &fails)
  }

  if fails == 0 {
    fmt.println("  PASS: routes wrap or stop, sections repeat (split runs included), a repeat at the end still terminates, a name resolves to one stop, and rejoin only ever moves the cursor forward, within its look-ahead, and only for real ground")
  }
}

// ===========================================================================
// Behaviour import: a set becomes a one-rule behaviour that PATROLS it.
//
// It used to become one walk_to node per waypoint, wired in a chain - and that chain was the single
// biggest thing wrong with the old model: 123 of the 322 nodes in the saved corpus were a route
// wearing graph clothes, and editing one meant dragging nodes rather than dragging points on a map.
// A route is already first-class and already has the better editor, so importing one now writes a
// behaviour that NAMES it. Which is also why the file is three lines instead of forty-five.
// ===========================================================================

waypoint_build_behaviour :: proc(set: Waypoint_Set, behaviour_name, route_name: string) -> (doc: Behaviour_Doc, ok: bool) {
  if len(set.waypoints) == 0 {
    fmt.eprintln("waypoints import: the set is empty.")
    return {}, false
  }
  b := rules_builder_begin()
  // A ONCE-THROUGH route needs the rule that ends the run, ABOVE the one that walks it. Without it the
  // behaviour would walk to the last stop and then sit there failing to patrol forever, which is a
  // worse answer than either looping or stopping - and importing a route should not hand you that.
  if set.once {
    rule_row(b, "The run is over", all(route_done()), fire_on_edge = true)
    rule_step(b, do_stop())
  }
  rule_row(b, "Walk the route", all(always()))
  rule_step(b, do_patrol())
  doc.name = strings.clone(behaviour_name)
  doc.desc = fmt.aprintf("patrol '%s' (%d stops%s)", route_name, len(set.waypoints), set.once ? ", once" : "")
  doc.route = strings.clone(route_name)
  doc.rules = rules_builder_end(b)
  return doc, true
}

// ===========================================================================
// Text commands  (waypoints <subcommand>) - dispatched from module_dispatch
// ===========================================================================

WAYPOINT_USAGE :: `waypoints subcommands:
  (no args) | status         the current set: name, count, map
  show                       list the waypoints in order, with what each one does
  add [<x,z>] [name...]      append one; no coords = at your feet
  rename <n> <name...>       name waypoint <n>
  move <n> <to>              reorder; the others close up around it
  delete <n>                 remove waypoint <n> (no gaps left behind)
  clear                      remove them all
  jump <n> [on|off]          get to <n> by JUMPING at it instead of walking (ledges)
  dwell <n> <secs>           stand at <n> for a while before walking on (0 = don't)
  section <n> [name...]      put <n> in a named section (no name takes it out)
  repeat <count> <section>   walk that section <count> times before carrying on
  loop [on|off]              walk it round and round (default), or once through and stop
  undo | redo
  save [name] | load <name> | list | erase <name>
  import <set> [as <chart>]  generate a behaviour that patrols a saved set`

waypoint_print_status :: proc(session: ^Session) {
  set := &session.waypoint_set
  name := set.name == "" ? "(unsaved)" : set.name
  where_at := ""
  if set.map_known {
    if live, ok := waypoint_current_map(session); ok && live != set.map_id {
      where_at = fmt.tprintf(", map %d - YOU ARE ON MAP %d", set.map_id, live)
    } else {
      where_at = fmt.tprintf(", map %d", set.map_id)
    }
  }
  fmt.printfln("waypoints: %s, %d point(s)%s, %s", name, len(set.waypoints), where_at, set.once ? "ONCE through" : "looping")
}

// One line per stop, and everything that is not the default said out loud. A route whose stops all
// just walk prints exactly what it always did.
waypoint_print_show :: proc(session: ^Session) {
  set := &session.waypoint_set
  waypoint_print_status(session)
  for point, i in set.waypoints {
    b := strings.builder_make(context.temp_allocator)
    fmt.sbprintf(&b, "  [%d] (%.1f, %.1f)", i + 1, point.position[0], point.position[1])
    if point.name != "" {
      fmt.sbprintf(&b, "  %s", point.name)
    }
    if point.move == .Jump {
      fmt.sbprint(&b, "  jump")
    }
    if point.dwell > 0 {
      fmt.sbprintf(&b, "  dwell %.1fs", point.dwell)
    }
    if point.section != "" {
      fmt.sbprintf(&b, "  in '%s'", point.section)
      if r := waypoint_section_repeat(set^, point.section); r > 1 {
        fmt.sbprintf(&b, " x%d", r)
      }
    }
    fmt.println(strings.to_string(b))
  }
  if len(set.waypoints) == 0 {
    fmt.println("  (no waypoints - place flags on the radar in W mode, or 'waypoints add')")
  }
}

// Parse a 1-based index argument into a 0-based one, printing why if it is not usable.
@(private = "file")
waypoint_parse_index :: proc(session: ^Session, arg: string, what: string) -> (index: int, ok: bool) {
  n, parsed := strconv.parse_int(arg)
  if !parsed {
    fmt.eprintfln("waypoints %s: '%s' is not a number (indices are 1-based, see 'waypoints show').", what, arg)
    return 0, false
  }
  index = n - 1
  if !waypoint_index_ok(session.waypoint_set, index) {
    fmt.eprintfln("waypoints %s: no waypoint %d (there are %d).", what, n, len(session.waypoint_set.waypoints))
    return 0, false
  }
  return index, true
}

cli_waypoints :: proc(session: ^Session, args: []string) {
  if len(args) == 0 {
    waypoint_print_status(session)
    return
  }
  switch args[0] {
  case "status":
    waypoint_print_status(session)

  case "show", "list-points":
    waypoint_print_show(session)

  case "add":
    waypoint_cmd_add(session, args[1:])

  case "rename":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints rename <n> <name...>   (no name clears it)")
      return
    }
    index, ok := waypoint_parse_index(session, args[1], "rename")
    if !ok {
      return
    }
    // No name at all clears it back to unnamed. The context menu's empty name box says it this way,
    // and there has to be SOME spelling of "it does not need a name after all".
    name := len(args) >= 3 ? strings.join(args[2:], " ", context.temp_allocator) : ""
    waypoint_rename(session, index, name)
    fmt.printfln("waypoints: [%d] is now '%s'.", index + 1, waypoint_label(session.waypoint_set, index))

  case "jump":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints jump <n> [on|off]   (jump AT the stop instead of walking to it)")
      return
    }
    index, ok := waypoint_parse_index(session, args[1], "jump")
    if !ok {
      return
    }
    // No argument TOGGLES. Every other per-stop setter takes a value, but this one is a flag and the
    // radar's context menu is a checkbox - "make it the other thing" is what you actually want to type.
    want := session.waypoint_set.waypoints[index].move != .Jump
    if len(args) >= 3 {
      want = args[2] != "off" && args[2] != "0" && args[2] != "false"
    }
    waypoint_set_move(session, index, want ? .Jump : .Walk)
    fmt.printfln("waypoints: [%d] is now a %s stop.", index + 1, want ? "JUMP" : "walk")

  case "dwell":
    if len(args) < 3 {
      fmt.eprintln("usage: waypoints dwell <n> <secs>   (0 = walk straight on)")
      return
    }
    index, ok := waypoint_parse_index(session, args[1], "dwell")
    if !ok {
      return
    }
    secs, parsed := strconv.parse_f64(args[2])
    if !parsed || secs < 0 {
      fmt.eprintfln("waypoints dwell: '%s' is not a number of seconds.", args[2])
      return
    }
    waypoint_set_dwell(session, index, f32(secs))
    if secs > 0 {
      fmt.printfln("waypoints: [%d] holds for %.1fs on arrival (rules keep being read while it does).", index + 1, secs)
    } else {
      fmt.printfln("waypoints: [%d] walks straight on.", index + 1)
    }

  case "section":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints section <n> [name...]   (no name takes it out of its section)")
      return
    }
    index, ok := waypoint_parse_index(session, args[1], "section")
    if !ok {
      return
    }
    name := len(args) >= 3 ? strings.join(args[2:], " ", context.temp_allocator) : ""
    waypoint_set_section(session, index, name)
    if name == "" {
      fmt.printfln("waypoints: [%d] is not in a section.", index + 1)
    } else {
      fmt.printfln("waypoints: [%d] is in '%s'.", index + 1, name)
    }

  case "repeat":
    if len(args) < 3 {
      fmt.eprintln("usage: waypoints repeat <count> <section...>   (count first - the name is the rest of the line)")
      return
    }
    count, parsed := strconv.parse_int(args[1])
    if !parsed || count < 1 {
      fmt.eprintfln("waypoints repeat: '%s' is not a count of 1 or more.", args[1])
      return
    }
    section := strings.join(args[2:], " ", context.temp_allocator)
    waypoint_snapshot(session)
    if !waypoint_section_set_repeat(&session.waypoint_set, section, count) {
      fmt.eprintfln("waypoints repeat: no waypoint is in a section called '%s' ('waypoints show' lists them).", section)
      return
    }
    if count > 1 {
      fmt.printfln("waypoints: '%s' is walked %d times before the route carries on.", section, count)
    } else {
      fmt.printfln("waypoints: '%s' is walked once.", section)
    }

  case "loop":
    // The FIELD is `once` (see the note on Waypoint_Set) but the command is `loop`, because looping is
    // what a route does and "turn the looping off" is the thought somebody actually has.
    want := session.waypoint_set.once // no argument toggles, as with `jump`
    if len(args) >= 2 {
      want = args[1] != "off" && args[1] != "0" && args[1] != "false"
    }
    waypoint_snapshot(session)
    session.waypoint_set.once = !want
    fmt.printfln("waypoints: the route %s.", want ? "loops" : "runs ONCE through and then stops")

  case "move":
    if len(args) < 3 {
      fmt.eprintln("usage: waypoints move <n> <to>")
      return
    }
    from, from_ok := waypoint_parse_index(session, args[1], "move")
    if !from_ok {
      return
    }
    to, to_ok := waypoint_parse_index(session, args[2], "move")
    if !to_ok {
      return
    }
    if !waypoint_move_to_index(session, from, to) {
      fmt.printfln("waypoints: [%d] is already there.", from + 1)
      return
    }
    fmt.printfln("waypoints: moved [%d] to [%d].", from + 1, to + 1)

  case "delete", "del":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints delete <n>   ('waypoints erase <name>' removes a saved SET)")
      return
    }
    index, ok := waypoint_parse_index(session, args[1], "delete")
    if !ok {
      return
    }
    label := strings.clone(waypoint_label(session.waypoint_set, index), context.temp_allocator)
    waypoint_delete(session, index)
    fmt.printfln("waypoints: deleted '%s' (%d left).", label, len(session.waypoint_set.waypoints))

  case "clear":
    waypoint_clear(session)
    fmt.println("waypoints: cleared ('waypoints undo' brings it back).")

  case "undo":
    if waypoint_undo(session) {
      fmt.printfln("waypoints: undone (%d point(s)).", len(session.waypoint_set.waypoints))
    } else {
      fmt.println("waypoints: nothing to undo.")
    }

  case "redo":
    if waypoint_redo(session) {
      fmt.printfln("waypoints: redone (%d point(s)).", len(session.waypoint_set.waypoints))
    } else {
      fmt.println("waypoints: nothing to redo.")
    }

  case "save":
    name := len(args) >= 2 ? args[1] : session.waypoint_set.name
    if name == "" {
      fmt.eprintln("usage: waypoints save <name>   (this set has no name yet)")
      return
    }
    if waypoint_save(session, name) {
      fmt.printfln("waypoints: saved %d point(s) -> %s", len(session.waypoint_set.waypoints), waypoint_file_path(name))
    }

  case "load":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints load <name>")
      return
    }
    if waypoint_load(session, args[1]) {
      waypoint_print_status(session)
    }

  case "list":
    waypoint_cmd_list(session)

  case "erase":
    if len(args) < 2 {
      fmt.eprintln("usage: waypoints erase <name>   ('waypoints delete <n>' removes one WAYPOINT)")
      return
    }
    path := waypoint_file_path(args[1])
    if !waypoint_exists(args[1]) {
      fmt.eprintfln("waypoints erase: no saved set '%s'.", args[1])
      return
    }
    if err := os.remove(path); err != nil {
      fmt.eprintfln("waypoints erase: could not remove %s (%v).", path, err)
      return
    }
    fmt.printfln("waypoints: erased %s.", path)

  case "import":
    waypoint_cmd_import(session, args[1:])

  case "help":
    fmt.println(WAYPOINT_USAGE)

  case:
    fmt.eprintfln("waypoints: unknown '%s'.", args[0])
    fmt.println(WAYPOINT_USAGE)
  }
}

waypoint_cmd_add :: proc(session: ^Session, args: []string) {
  position: [2]f32
  rest := args
  // An explicit "x,z" first argument wins; otherwise place at the player's feet, the same
  // walk-and-place gesture `fence add` offers.
  if len(args) >= 1 {
    if p, ok := parse_vec2_literal(args[0]); ok {
      position = p
      rest = args[1:]
    } else {
      x, z, player_ok := waypoint_player_xz(session)
      if !player_ok {
        return
      }
      position = {x, z}
    }
  } else {
    x, z, player_ok := waypoint_player_xz(session)
    if !player_ok {
      return
    }
    position = {x, z}
  }
  name := len(rest) > 0 ? strings.join(rest, " ", context.temp_allocator) : ""
  index := waypoint_place(session, position, name)
  fmt.printfln("waypoints: [%d] %s at (%.1f, %.1f)", index + 1, waypoint_label(session.waypoint_set, index), position[0], position[1])
}

// Where to drop an "at the player" waypoint. Prints why if the position is not readable.
@(private = "file")
waypoint_player_xz :: proc(session: ^Session) -> (x, z: f32, ok: bool) {
  if !session.attached {
    fmt.eprintln("waypoints: attach first, or give explicit coords (waypoints add <x,z>).")
    return 0, 0, false
  }
  position, position_ok := read_player_pos(session)
  if !position_ok {
    fmt.eprintln("waypoints: could not read player position - run 'setup <name>'.")
    return 0, 0, false
  }
  return position[0], position[2], true
}

waypoint_cmd_list :: proc(session: ^Session) {
  dir := waypoint_dir_path()
  names := waypoint_list_names()
  if len(names) == 0 {
    fmt.printfln("waypoints: no saved sets yet (%s).", dir)
    return
  }
  live_map, live_ok := waypoint_current_map(session)
  fmt.printfln("saved waypoint sets in %s:", dir)
  for name in names {
    set, ok := waypoint_read(name)
    if !ok {
      fmt.printfln("  %-24s (unreadable)", name)
      continue
    }
    elsewhere := ""
    if set.map_known && live_ok && set.map_id != live_map {
      elsewhere = fmt.tprintf("  [map %d - not the map you are on]", set.map_id)
    }
    fmt.printfln("  %-24s %d point(s)%s", name, len(set.waypoints), elsewhere)
    waypoint_set_free(&set)
  }
}

waypoint_cmd_import :: proc(session: ^Session, args: []string) {
  if len(args) < 1 {
    fmt.eprintln("usage: waypoints import <set> [as <chart>]")
    return
  }
  set_name := args[0]
  chart_name := set_name
  if len(args) >= 3 && args[1] == "as" {
    chart_name = args[2]
  } else if len(args) == 2 {
    chart_name = args[1]
  }
  set, ok := waypoint_read(set_name)
  if !ok {
    fmt.eprintfln("waypoints import: no saved set '%s'. 'waypoints list' to see them.", set_name)
    return
  }
  defer waypoint_set_free(&set)
  if !bhv_name_ok(chart_name) {
    fmt.eprintfln("waypoints import: '%s' is not a usable chart name - %s.", chart_name, BHV_NAME_RULE)
    return
  }
  // Refuse rather than overwrite: a chart is hand-edited work, and "import" is not a word anyone
  // expects to destroy some. `as <name>` is the way to say where it should go instead.
  if bhv_exists(chart_name) {
    fmt.eprintfln("waypoints import: chart '%s' already exists - use 'waypoints import %s as <chart>'.", chart_name, set_name)
    return
  }
  if set.map_known {
    if live, live_ok := waypoint_current_map(session); live_ok && live != set.map_id {
      fmt.printfln("waypoints import: NOTE - '%s' was recorded on map %d and you are on map %d; the coordinates will not mean the same place.", set_name, set.map_id, live)
    }
  }
  doc, built := waypoint_build_behaviour(set, chart_name, set_name)
  if !built {
    return
  }
  defer behaviour_doc_free(&doc)
  if !bhv_save(&doc) {
    return
  }
  fmt.printfln(
    "waypoints: '%s' (%d point(s)) -> behaviour '%s', %d rule(s) that walk it.",
    set_name,
    len(set.waypoints),
    chart_name,
    len(doc.rules),
  )
  fmt.printfln("  'script show %s' to read it; add rules ABOVE the patrol one for anything that should interrupt the walk.", chart_name)
}
