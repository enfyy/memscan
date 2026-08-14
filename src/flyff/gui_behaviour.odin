package flyff

import "core:fmt"
import "core:strings"
import rl "vendor:raylib"

import imgui "../../lib/odin-imgui"

// ===========================================================================
// The behaviour surface: a transport strip and a chart browser.
//
// Same contract as the rest of gui.odin - this runs in the exec_mutex-UNLOCKED draw phase, so it reads
// the Gui_Frame snapshot and issues every action as a CLI command through panel_enqueue. There is not a
// single behaviour operation here that you could not type.
//
// THE DIRECTORY IS READ FROM THE DRAW PHASE, and that is deliberate rather than sloppy: the behaviours
// folder is not session state - no lock protects it and the watcher never touches it - so snapshotting it
// under exec_mutex would buy nothing and would put a filesystem hit on the locked path, which is the one
// place that must stay short. It is throttled and refreshed on demand exactly like the attach dialog's
// process scan (gui_scan_processes).
// ===========================================================================

BROWSER_SCAN_INTERVAL :: 1.5 // seconds between directory scans while the browser is open

// Tile metrics. A tile is a FULL-WIDTH row now, so the only fixed numbers are the inside padding and the
// icon gutter - the height falls out of the two text lines, and the width out of the dialog. Every tile's
// contents are placed from these two constants by gui_bhv_tile_body and nowhere else, which is the point:
// the old per-call-site offsets are how "test" ended up hanging off the right edge on its own baseline.
TILE_PAD :: f32(12) // inside padding, all four sides
TILE_GUTTER :: f32(30) // the icon column, between the left padding and the text column
TILE_LINE_GAP :: f32(4) // between the title line and the line under it

// One row in the browser. Every behaviour is a FILE, so there is exactly one row per file and no
// second kind to distinguish - the `builtin` / `shadowed` pair went with the built-in registry, and
// with it the state where two tiles were both called `hunt`.
//
// Everything past the name is read out of the file by the scan, which already parses it for the blurb.
// The tile is the editor's card seen from outside - same category icon, same counts - so it reads off
// the same three facts a card's headline does.
Gui_Bhv_Row :: struct {
  name:       string, // owned
  blurb:      string, // owned ("" when the file carries no `desc`)
  // The FIRST rule's WHEN, as one line, and its category. The answer to "what would this take over on"
  // is the top rule's condition, because arming a behaviour arms its whole list and the list is read
  // in order.
  trigger:    string, // owned
  category:   Block_Cat,
  route:      string, // owned ("" when the behaviour walks no route)
  rule_count: int,
}

gui_free_bhv_rows :: proc(ps: ^Panel_State) {
  for r in ps.browser_rows {
    delete(r.name)
    delete(r.blurb)
    delete(r.trigger)
    delete(r.route)
  }
  clear(&ps.browser_rows)
}

// Rebuild the row list from the behaviours DIRECTORY, which is the whole of what exists. Mirrors
// `script list` exactly, so the browser and the console can never disagree about what is there.
gui_scan_behaviours :: proc(ps: ^Panel_State) {
  gui_free_bhv_rows(ps)
  for s in bhv_list_names() {
    row := Gui_Bhv_Row {
      name  = strings.clone(s),
      blurb = strings.clone(""),
    }
    // Read the CONTENT for the blurb and the top rule's condition. This is a file parse per saved
    // behaviour per scan, which is why the scan is throttled to BROWSER_SCAN_INTERVAL - the same
    // reasoning as the directory listing itself (see the note at the top of this file).
    if doc, ok := bhv_open(s, quiet = true); ok {
      delete(row.blurb)
      row.blurb = strings.clone(doc.desc)
      row.trigger = gui_bhv_rules_trigger_text(&doc)
      row.route = strings.clone(doc.route)
      row.rule_count = len(doc.rules)
      row.category = len(doc.rules) > 0 ? event_cat(doc.rules[0].condition.first_row) : .Flow
      behaviour_doc_free(&doc)
    } else {
      // A file this build refuses (a pre-cutover graph) still gets a row - it is on disk and hiding it
      // would leave you wondering where it went - but it has nothing to describe itself with.
      row.trigger = strings.clone("")
      row.route = strings.clone("")
    }
    append(&ps.browser_rows, row)
  }
  ps.browser_scan_at = rl.GetTime()
  ps.browser_rescan = false
}

// The top rule's WHEN, spelled the way `script show` spells it. Owned by the caller.
@(private = "file")
gui_bhv_rules_trigger_text :: proc(doc: ^Behaviour_Doc) -> string {
  if len(doc.rules) == 0 {
    return strings.clone("")
  }
  b := strings.builder_make(context.temp_allocator)
  script_write_condition(&b, doc.rules[0].condition, true)
  return strings.clone(strings.to_string(b))
}

// ===========================================================================
// Behaviour dock (bottom-centre, over the map)
// ===========================================================================

DOCK_LOAD_H :: f32(38) // the idle Load button: the only thing down there, so it gets to be big
DOCK_NAME_H :: f32(28) // once a chart is loaded the same button shrinks and yields the middle to the transport
DOCK_GAP :: f32(6)

// The behaviour surface's one permanent control, anchored bottom-centre rather than parked in the
// top-left toolbar: "which chart is loaded" and "pause it" are a single thought, so they are a single
// row, and that row belongs under the map next to nothing else.
//
// Idle it is one wide Load button. Running, the button shrinks to the chart's NAME and steps aside to
// the left of the transport - the media controls take the middle, which is where the eye goes for them.
// The row is centred by hand (measure everything, then indent) because ImGui has no "centre this row"
// and an auto-resized window only centres itself, not its contents.
gui_behaviour_dock :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  vp := imgui.GetMainViewport()
  imgui.SetNextWindowPos(
    {vp.Pos.x + vp.Size.x * 0.5, vp.Pos.y + vp.Size.y - px(TOOLBAR_PAD)},
    .Always,
    {0.5, 1}, // pivot: bottom-centre of the window onto the bottom-centre of the viewport
  )
  // The controls ARE the dock - no panel behind them, same as the recenter puck. A surface under a row
  // of pills reads as a box inside a box, and the map is the thing the box would be covering.
  imgui.PushStyleVarImVec2(.WindowPadding, {0, 0})
  imgui.PushStyleVar(.WindowBorderSize, 0)
  imgui.PushStyleColorImVec4(.WindowBg, {0, 0, 0, 0})
  defer imgui.PopStyleColor(1)
  defer imgui.PopStyleVar(2)
  defer imgui.End()
  if !imgui.Begin("##bhvdock", nil, {.NoTitleBar, .NoResize, .NoMove, .NoScrollbar, .NoSavedSettings, .AlwaysAutoResize, .NoNavInputs, .NoDocking}) {
    return
  }

  if !f.script_active {
    if gui_text_button("dockload", "Load", DOCK_LOAD_H, 30, true, "Behaviour charts - pick one to run  ('script list')") {
      ps.browser_open = true
      ps.browser_rescan = true
    }
    return
  }

  // --- running: measure the whole row first, then place it
  name := fmt.ctprintf("%s", gui_ellipsize(f.script_name, 22))
  name_w := gui_text_button_w(name, 14)
  gap := px(DOCK_GAP)
  row_w := name_w + 3 * (gap + px(ICON_BTN)) // pause/resume, reset, stop - the step button went with the pc

  // The step readout, above the controls: position plus the block actually executing right now.
  line := f.script_line
  col := COL_ACCENT
  if f.script_in_watcher {
    // Worth calling out loudly: the step counter is frozen on the SUSPENDED step while an always-on
    // behaviour has the tick, so without this the dock looks stuck.
    line = fmt.tprintf("always on: %s", line)
    col = COL_WARN
  } else if f.script_paused {
    col = COL_TEXT_DIM
  }
  status := fmt.ctprintf("step %d/%d   %s", f.script_pc, f.script_len, line == "" ? "(starting)" : line)
  status_w := imgui.CalcTextSize(status).x

  // WHICH RULE HAS CONTROL, above the step line, as one chip per rule in the order they are read. It
  // used to be a single string with `> ` and `- ` glued in front of each name, which said the same
  // thing and read as a log line - the list's whole claim is that it is a LIST and the first true one
  // wins, so drawing it as separated rows with the live one lit is the claim made visible.
  chips := make([dynamic]cstring, 0, f.rule_count, context.temp_allocator)
  chips_w := f32(0)
  for i in 0 ..< f.rule_count {
    row := f.rules[i]
    label := row.fires > 0 \
    ? fmt.ctprintf("%s  x%d", gui_ellipsize(row.label, 26), row.fires) \
    : fmt.ctprintf("%s", gui_ellipsize(row.label, 26))
    append(&chips, label)
    if i > 0 {
      chips_w += px(5)
    }
    chips_w += gui_chip_w(label)
  }

  w := max(row_w, status_w, chips_w)
  x0 := imgui.GetCursorPosX()

  if len(chips) > 0 {
    imgui.SetCursorPosX(x0 + (w - chips_w) * 0.5)
    cp := imgui.GetCursorScreenPos()
    imgui.Dummy({chips_w, gui_chip_h()})
    cdl := imgui.GetWindowDrawList()
    x := cp.x
    for label, i in chips {
      cw := gui_chip_w(label)
      live := f.rules[i].live
      gui_chip_draw(cdl, {x, cp.y}, cw, label, live ? COL_ACCENT : COL_TEXT_DIM, live, false, true)
      x += cw + px(5)
    }
    if imgui.IsItemHovered() {
      imgui.SetTooltip("This behaviour's rules, in the order they are read. Every tick the list is read top to bottom and the first one whose WHEN holds runs - the lit one is that rule.")
    }
  }

  // Drawn by hand with a 1px near-black shadow (same reasoning as the gauges' inline value): this line
  // sits directly on the map, and the map is whatever colour the terrain happens to be.
  imgui.SetCursorPosX(x0 + (w - status_w) * 0.5)
  sp := imgui.GetCursorScreenPos()
  imgui.Dummy({status_w, imgui.GetTextLineHeight()})
  dl := imgui.GetWindowDrawList()
  imgui.DrawList_AddText(dl, {sp.x + 1, sp.y + 1}, u32_of({0, 0, 0, 0.75}), status)
  imgui.DrawList_AddText(dl, sp, u32_of(col), status)

  imgui.SetCursorPosX(x0 + (w - row_w) * 0.5)
  if gui_text_button("dockname", name, DOCK_NAME_H, 14, false, fmt.ctprintf("Running '%s' - click for the chart browser", f.script_name)) {
    ps.browser_open = true
    ps.browser_rescan = true
  }
  imgui.SameLine(0, gap)

  // One button that is play OR pause, never both - the control shows what pressing it will do.
  if f.script_paused {
    if gui_icon_button("tp_play", ICON_PLAY, true, "Resume  ('script resume')", COL_OK) {
      panel_enqueue(ps, "script resume")
    }
  } else {
    if gui_icon_button("tp_pause", ICON_PAUSE, false, "Pause - freezes the whole machine, always-on behaviours included  ('script pause')") {
      panel_enqueue(ps, "script pause")
    }
  }
  imgui.SameLine(0, gap)
  if gui_icon_button("tp_reset", ICON_REPLAY, false, "Start the list over - every rule re-armed  ('script reset')") {
    panel_enqueue(ps, "script reset")
  }
  imgui.SameLine(0, gap)
  if gui_icon_button("tp_stop", ICON_STOP, false, "Stop - anything in flight is torn down  ('script stop')", COL_BAD) {
    panel_enqueue(ps, "script stop")
  }
}

// ===========================================================================
// Behaviour browser
// ===========================================================================

gui_behaviour_browser :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  if ps.browser_rescan || rl.GetTime() - ps.browser_scan_at > BROWSER_SCAN_INTERVAL {
    gui_scan_behaviours(ps)
  }
  gui_browser_window(ps, f)
  // The name prompts are drawn AFTER the browser's End, not nested inside it: a window begun while
  // another is open is still a sibling, but it would be ordered behind it and the backdrop dim would be
  // applied twice.
  gui_bhv_name_prompt(ps, &ps.rename_from, ps.rename_buf[:], "Rename", "rename")
  gui_bhv_name_prompt(ps, &ps.dup_from, ps.dup_buf[:], "Duplicate", "duplicate")
}

@(private = "file")
gui_browser_window :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  // Taller than one screen of tiles needs: the grid is the whole dialog now, and a browser you have to
  // scroll after every third behaviour is one you stop reading.
  if !gui_begin_dialog("Behaviours", 640, 660, &ps.browser_open) {
    imgui.End()
    return
  }
  defer imgui.End()

  // Full width, and with no sentence beside it: the search is the only thing on this line, so anything
  // sharing the row was just narrowing it. What a click does is on the tiles' own tooltips.
  imgui.SetNextItemWidth(-1)
  imgui.InputTextWithHint("##bhvfilter", "search behaviours", cstring(raw_data(ps.browser_filter[:])), len(ps.browser_filter))
  filter := strings.to_lower(strings.trim_space(panel_buf_str(ps.browser_filter[:])), context.temp_allocator)

  imgui.Dummy({0, 2})

  // A FILTER, where there used to be a second tab.
  //
  // The tab was called "Interrupts" and it was a checklist - a different rendering of the same files,
  // with its own wording, its own two paragraphs of explanation and its own right-click menu. But there
  // is only one kind of document: "always on" is a STATE a behaviour can be in, not a kind it can be,
  // and the state belongs on the tile. So the second tab became a filter over the one grid, and the
  // toggle moved onto the row it is about.
  behaviours := len(ps.browser_rows)
  armed := f.armed_watcher_count
  if gui_chip("bhvall", fmt.ctprintf("All (%d)", behaviours), COL_ACCENT, !ps.browser_armed_only, "Every saved behaviour.") {
    ps.browser_armed_only = false
  }
  imgui.SameLine(0, px(6))
  if gui_chip("bhvarmed", fmt.ctprintf("Always on (%d)", armed), COL_OK, ps.browser_armed_only, ED_ALWAYS_ON_TIP) {
    ps.browser_armed_only = true
  }
  imgui.Dummy({0, px(4)})

  // The list stops short of the bottom so the footer has a line; without the reservation the child
  // takes the whole remaining height and the footer lands outside the window.
  footer := imgui.GetTextLineHeightWithSpacing()
  if imgui.BeginChild("##bhvgrid", {0, -footer}, {}) {
    gui_bhv_tile_section(ps, f, filter)
  }
  imgui.EndChild()

  // Where the files are, trimmed from the LEFT: a long absolute path's informative half is its tail.
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted(gui_fit_right(bhv_dir_path(), imgui.GetContentRegionAvail().x))
  imgui.PopStyleColor(1)
}

// Shorten <s> from the BACK until it fits <avail> pixels, suffixed with an ellipsis. The ordinary
// direction, for a name or a blurb whose informative half is its head.
//
// Package-visible rather than file-private: every hand-drawn row in this UI has to fit strings into a
// width it computed, so the leaderboard rows use both of these too. Nothing about them is behaviour-
// specific.
gui_fit :: proc(s: string, avail: f32) -> cstring {
  out := fmt.ctprintf("%s", s)
  if avail <= 0 {
    return ""
  }
  if imgui.CalcTextSize(out).x <= avail {
    return out
  }
  for n := len(s) - 1; n > 0; n -= 1 {
    out = fmt.ctprintf("%s...", s[:n])
    if imgui.CalcTextSize(out).x <= avail {
      return out
    }
  }
  return ""
}

// Shorten <s> from the front until it fits <avail> pixels, prefixed with an ellipsis.
gui_fit_right :: proc(s: string, avail: f32) -> cstring {
  out := fmt.ctprintf("%s", s)
  if imgui.CalcTextSize(out).x <= avail {
    return out
  }
  for i := 1; i < len(s); i += 1 {
    out = fmt.ctprintf("...%s", s[i:])
    if imgui.CalcTextSize(out).x <= avail {
      return out
    }
  }
  return "..."
}

// What "always on" means, in one place. The editor's toggle, the browser's filter and this file's
// tiles all point at it, which is the whole reason it is a constant: three surfaces explaining the same
// mechanism in three sets of words is how "always watch" and "Interrupts" ended up on screen together.
ED_ALWAYS_ON_TIP ::
  "Armed: this behaviour's rules are read whatever else is happening - above the rules of whatever is " +
  "running - and the first one whose WHEN holds takes over. The behaviour underneath is suspended " +
  "mid-step and resumes exactly where it was.\n\n" +
  "ANY behaviour can be armed. One with a single 'once' rule is what you usually want; a whole farm " +
  "loop armed this way would take over and never give the tick back."

// Is <name> armed, and is it happy? Off the frame snapshot - the draw phase may not read the session.
@(private = "file")
gui_bhv_armed :: proc(f: ^Gui_Frame, name: string) -> (armed: bool, why: string) {
  for i in 0 ..< f.armed_watcher_count {
    if f.armed[i].name == name {
      return true, f.armed[i].ok ? "" : f.armed[i].why
    }
  }
  return false, ""
}

// Every behaviour, as tiles.
@(private = "file")
gui_bhv_tile_section :: proc(ps: ^Panel_State, f: ^Gui_Frame, filter: string) {
  // The New tile is first and is never filtered out by the SEARCH: it is the way IN to the editor, and
  // hiding it behind a query that happens to match nothing is the moment you most want to make one. The
  // armed filter does hide it, because "start a new behaviour" is not an answer to "what is armed".
  if !ps.browser_armed_only {
    gui_bhv_new_tile(ps)
  }
  matched := 0
  for &r in ps.browser_rows {
    if filter != "" && !strings.contains(strings.to_lower(r.name, context.temp_allocator), filter) {
      continue
    }
    armed, _ := gui_bhv_armed(f, r.name)
    if ps.browser_armed_only && !armed {
      continue
    }
    matched += 1
    gui_bhv_tile(ps, f, &r)
  }
  if ps.browser_armed_only {
    matched += gui_bhv_orphan_rows(ps, f)
  }
  if matched == 0 {
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    switch {
    case filter != "":
      imgui.TextUnformatted("Nothing matches that.")
    case ps.browser_armed_only:
      imgui.TextWrapped("Nothing is always on. Open a behaviour and turn on 'Always on' to have its rules read above whatever is running.")
    case:
      imgui.TextUnformatted("No behaviours yet - the + tile starts one.")
    }
    imgui.PopStyleColor(1)
  }
}

// An armed name whose FILE IS GONE. It still occupies a slot and still says so in `status`, so it has
// to be reachable here - otherwise the only way to clear it is the console. Drawn as a red row rather
// than a tile because there is nothing behind it to open, run or configure.
@(private = "file")
gui_bhv_orphan_rows :: proc(ps: ^Panel_State, f: ^Gui_Frame) -> (shown: int) {
  for i in 0 ..< f.armed_watcher_count {
    seen := false
    for r in ps.browser_rows {
      if r.name == f.armed[i].name {
        seen = true
        break
      }
    }
    if seen {
      continue
    }
    shown += 1
    imgui.PushID(fmt.ctprintf("orphan%s", f.armed[i].name))
    imgui.PushStyleColorImVec4(.Text, COL_BAD)
    imgui.TextUnformatted(fmt.ctprintf("%s", f.armed[i].name))
    imgui.PopStyleColor(1)
    imgui.SameLine(0, px(10))
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextUnformatted("its file is gone")
    imgui.PopStyleColor(1)
    imgui.SameLine(0, px(10))
    if imgui.SmallButton("Forget it") {
      panel_enqueue(ps, fmt.tprintf("alwayson off %s", f.armed[i].name))
    }
    imgui.PopID()
  }
  return
}

// What one tile says, independent of how it is drawn. Both kinds of tile fill this and hand it to
// gui_bhv_tile_body, so their layouts cannot drift apart - there is only one layout.
@(private = "file")
Bhv_Tile_Text :: struct {
  icon:      rune,
  icon_col:  imgui.Vec4,
  title:     string,
  title_col: imgui.Vec4,
  tag:       string, // the status word: first thing on the second line
  tag_col:   imgui.Vec4,
  sub:       string, // the blurb, after the tag; always dim
  tail:      string, // right-aligned badge on the TITLE line ("" = none)
}

// A tile's height: whatever two lines of text plus the padding come to. Not a constant, because the font
// is rasterized at ui_scale and a hardcoded height would clip at the large end.
@(private = "file")
gui_bhv_tile_h :: proc() -> f32 {
  return px(TILE_PAD) * 2 + imgui.GetTextLineHeight() * 2 + px(TILE_LINE_GAP)
}

// Draw a tile's contents over its button frame (same trick as gui_icon_button - a Selectable would give
// none of this layout control). THE only place tile text is positioned:
//
//   pad |icon| text column ................................. [tail] | pad
//   pad |    | tag  sub .................................           | pad
//
// Both lines share one left edge, the tail is right-aligned on the title's baseline rather than floated
// near the corner, and every string is fitted to the room actually left over.
@(private = "file")
gui_bhv_tile_body :: proc(rmin, rmax: imgui.Vec2, t: Bhv_Tile_Text) {
  dl := imgui.GetWindowDrawList()
  pad := px(TILE_PAD)
  lh := imgui.GetTextLineHeight()
  tx := rmin.x + pad + px(TILE_GUTTER)
  y0 := rmin.y + pad
  y1 := y0 + lh + px(TILE_LINE_GAP)
  right := rmax.x - pad

  gui_draw_icon(dl, rmin.x + pad + px(TILE_GUTTER) * 0.5, (rmin.y + rmax.y) * 0.5, t.icon, t.icon_col)

  // --- title line, with the badge claiming its width first
  title_room := right - tx
  if t.tail != "" {
    tail := fmt.ctprintf("%s", t.tail)
    tw := imgui.CalcTextSize(tail).x
    imgui.DrawList_AddText(dl, {right - tw, y0}, u32_of(COL_TEXT_DIM), tail)
    title_room -= tw + px(12)
  }
  imgui.DrawList_AddText(dl, {tx, y0}, u32_of(t.title_col), gui_fit(t.title, title_room))

  // --- second line: the status word, then the blurb in whatever is left
  x := tx
  if t.tag != "" {
    tag := gui_fit(t.tag, right - x)
    imgui.DrawList_AddText(dl, {x, y1}, u32_of(t.tag_col), tag)
    x += imgui.CalcTextSize(tag).x + px(10)
  }
  if t.sub != "" && x < right {
    imgui.DrawList_AddText(dl, {x, y1}, u32_of(tint(COL_TEXT_DIM, 0.9)), gui_fit(t.sub, right - x))
  }
}

// The first tile: start a blank chart in the node editor. Drawn as an outline rather than a filled
// button so it reads as "the empty slot", not as another behaviour that happens to be called New.
@(private = "file")
gui_bhv_new_tile :: proc(ps: ^Panel_State) {
  imgui.PushID("##newtile")
  defer imgui.PopID()
  imgui.PushStyleColorImVec4(.Button, tint(COL_ACCENT, 0.10))
  imgui.PushStyleColorImVec4(.ButtonHovered, tint(COL_ACCENT, 0.22))
  imgui.PushStyleColorImVec4(.ButtonActive, tint(COL_ACCENT, 0.32))
  imgui.PushStyleColorImVec4(.Border, tint(COL_ACCENT, 0.55))
  clicked := imgui.Button("##new", {imgui.GetContentRegionAvail().x, gui_bhv_tile_h()})
  imgui.PopStyleColor(4)

  gui_bhv_tile_body(
    imgui.GetItemRectMin(),
    imgui.GetItemRectMax(),
    {
      icon = ICON_ADD,
      icon_col = COL_ACCENT,
      title = "New behaviour",
      title_col = COL_TEXT,
      tag = "open the editor",
      tag_col = COL_TEXT_DIM,
    },
  )
  if imgui.IsItemHovered() {
    imgui.SetTooltip("Write a behaviour as a list of rules - WHEN something holds, DO these steps. It is saved to a .bhv file when you hit Save.")
  }
  if clicked {
    ps.browser_open = false
    gui_editor_new(ps)
  }
}

// One chart, as a tile. **Load** runs it and closes the browser; clicking the tile itself opens it in
// the editor; right-click is the menu of everything else.
//
// Running used to be the whole-tile click, which meant a stray click anywhere on a row launched a
// behaviour at a live character. Starting something is the one action here worth aiming at, so it got
// its own button, and the tile kept a click that cannot cost you anything.
@(private = "file")
gui_bhv_tile :: proc(ps: ^Panel_State, f: ^Gui_Frame, r: ^Gui_Bhv_Row) {
  running := f.script_active && f.script_name == r.name

  // ctprintf, not raw_data(r.name): an Odin string is not NUL-terminated, so handing its bytes to a
  // cstring parameter reads past the end.
  imgui.PushID(fmt.ctprintf("%s", r.name))
  defer imgui.PopID()

  if running {
    imgui.PushStyleColorImVec4(.Button, tint(COL_OK, 0.22))
    imgui.PushStyleColorImVec4(.ButtonHovered, tint(COL_OK, 0.34))
    imgui.PushStyleColorImVec4(.ButtonActive, tint(COL_OK, 0.46))
    imgui.PushStyleColorImVec4(.Border, tint(COL_OK, 0.8))
  } else {
    imgui.PushStyleColorImVec4(.Button, tint(COL_TRACK, 0.85))
    imgui.PushStyleColorImVec4(.ButtonHovered, {0.184, 0.239, 0.310, 1.0})
    imgui.PushStyleColorImVec4(.ButtonActive, {0.235, 0.310, 0.400, 1.0})
    imgui.PushStyleColorImVec4(.Border, COL_BORDER)
  }
  // The Load button sits INSIDE the tile, right-aligned against its padding. The tile is submitted
  // with SetNextItemAllowOverlap so the button - drawn after it, therefore on top - can take the hover
  // and the click off it. An AllowOverlap item only counts as hovered if it was ALREADY the hovered
  // item on the previous frame, which is exactly what hands the pointer over when it crosses onto the
  // button, and what stops a click on Load from also opening the editor.
  //
  // Two things that are NOT the way to do this, both tried:
  //   - Narrowing the tile and putting the button beside it. That is what this replaced: it reads as
  //     two controls in a row rather than as one row with an action on it.
  //   - Placing the button with SetCursorScreenPos and then putting the cursor back. A cursor move
  //     that no item follows is what EndChild asserts on ("Code uses SetCursorPos() to extend
  //     window/parent boundaries"), and it fired on whichever tile happened to be drawn last.
  // Ordinary flow - SameLine, then cursor moves an item immediately follows - has no such hazard.
  armed, armed_why := gui_bhv_armed(f, r.name)
  loadable := r.rule_count > 0 // a file this build refuses parses to nothing, and running it would too

  tile_h := gui_bhv_tile_h()
  load_label: cstring = running ? "Restart" : "Load"
  load_w := gui_text_button_w(load_label, 16)
  arm_label: cstring = "Always on"
  arm_w := gui_text_button_w(arm_label, 10)
  load_h := f32(24)
  row_x := imgui.GetCursorPosX()
  row_y := imgui.GetCursorPosY()
  tile_w := imgui.GetContentRegionAvail().x
  imgui.SetNextItemAllowOverlap()
  clicked := imgui.Button("##tile", {tile_w, tile_h})
  imgui.PopStyleColor(4)
  hovered := imgui.IsItemHovered()
  tile_min := imgui.GetItemRectMin()
  tile_max := imgui.GetItemRectMax()

  // ICON AND COUNT off the file's own rules, so a tile says the same three things a card's headline
  // does: what this is about, how big it is, and what state it is in. It used to be one generic
  // document glyph on every row, which made a grid of behaviours look like a grid of nothing.
  icon := loadable ? ed_cat_icon(r.category) : ICON_FILE
  icon_col := loadable ? ed_cat_color(r.category) : COL_TEXT_DIM
  tail := ""
  switch {
  case !loadable:
    tail = "will not load"
  case r.route != "":
    tail = fmt.tprintf("%d rule%s  -  %s", r.rule_count, r.rule_count == 1 ? "" : "s", r.route)
  case:
    tail = fmt.tprintf("%d rule%s", r.rule_count, r.rule_count == 1 ? "" : "s")
  }
  // One tag line, and RUNNING wins it: what a behaviour is doing right now outranks what it is set to
  // do when you are not looking.
  tag := ""
  tag_col := COL_TEXT_DIM
  switch {
  case running:
    tag = f.script_paused ? "PAUSED" : "running"
    tag_col = f.script_paused ? COL_WARN : COL_OK
  case armed_why != "":
    tag = armed_why
    tag_col = COL_BAD
  case armed:
    tag = "always on"
    tag_col = COL_OK
  }
  // The text stops where the buttons start. Handing gui_bhv_tile_body a narrower rect is all it takes:
  // it fits the title and right-aligns the badge against whatever rect it is given, so the buttons'
  // width comes off the box rather than being special-cased inside the one layout proc.
  text_max := tile_max
  text_max.x -= load_w + arm_w + px(TILE_PAD) + px(6)
  gui_bhv_tile_body(
    tile_min,
    text_max,
    {icon = icon, icon_col = icon_col, title = r.name, title_col = COL_TEXT, tag = tag, tag_col = tag_col, sub = r.blurb, tail = tail},
  )

  if hovered {
    if r.blurb != "" {
      imgui.SetTooltip("%s", fmt.ctprintf("%s\n\nClick to open it in the editor.  Right-click: more.", r.blurb))
    } else {
      imgui.SetTooltip("Click to open it in the editor.  Right-click: more.")
    }
  }
  // The tile itself opens the editor - the one click on this row that cannot start anything.
  if clicked {
    name := strings.clone(r.name, context.temp_allocator)
    ps.browser_open = false
    gui_editor_open(ps, name)
  }

  // The right-click menu binds to the LAST ITEM, so it has to be claimed here while that is still the
  // tile - after the Load button it would bind to the button and the tile would stop answering.
  if imgui.BeginPopupContextItem("##ctx") {
    if imgui.Selectable("Run") {
      panel_enqueue(ps, fmt.tprintf("script run %s", r.name))
    }
    if running {
      if imgui.Selectable("Stop") {
        panel_enqueue(ps, "script stop")
      }
    }
    // Two doors into the same editor. "Settings" lands straight in the behaviour-settings popup - its
    // description, its route, its collision gate - which is what you want when you are retuning a
    // behaviour rather than rewriting it.
    if imgui.Selectable("Settings...") {
      name := strings.clone(r.name, context.temp_allocator)
      ps.browser_open = false
      gui_editor_open(ps, name, true)
    }
    if imgui.Selectable("Open in editor") {
      name := strings.clone(r.name, context.temp_allocator)
      ps.browser_open = false
      gui_editor_open(ps, name)
    }
    if armed {
      // Fire it once with the trigger ignored - the only way to see what an armed behaviour DOES
      // without standing in front of whatever is supposed to set it off.
      if imgui.Selectable("Test it now (ignores the WHEN)") {
        panel_enqueue(ps, fmt.tprintf("alwayson test %s", r.name))
        ps.browser_open = false
      }
    }
    imgui.Separator()
    if imgui.Selectable("Duplicate...") {
      delete(ps.dup_from)
      ps.dup_from = strings.clone(r.name)
      panel_buf_set(ps.dup_buf[:], fmt.tprintf("%s_copy", r.name))
    }
    if imgui.Selectable("Rename...") {
      delete(ps.rename_from)
      ps.rename_from = strings.clone(r.name)
      panel_buf_set(ps.rename_buf[:], r.name)
    }
    // Deleting one of the three DEFAULTS (auto, hunt, sweep) is not destructive: the next start writes
    // it back, and `script reseed` does it now. That is what replaced "delete the file to get the
    // built-in back" when the built-ins stopped existing.
    if imgui.Selectable("Delete") {
      // Disarm FIRST: a deleted file that is still armed becomes an orphan row nobody asked for.
      panel_enqueue(ps, fmt.tprintf("alwayson off %s", r.name))
      panel_enqueue(ps, fmt.tprintf("script delete %s", r.name))
      ps.browser_rescan = true
    }
    imgui.EndPopup()
  }

  // --- Load, back on the tile's line and inside its right-hand padding.
  //
  // SameLine rejoins the row first, so ItemSize measures the button against the tile's line height
  // rather than starting a new one; the cursor moves are window-local (SetCursorPosX/Y are the exact
  // inverses of the GetCursorPosX/Y read above the tile, groups and scroll included) and are followed
  // immediately by an item, which is the condition ImGui asks for. Because the button is shorter than
  // the tile and centred in it, the row still advances by the tile's height and the grid is unchanged.
  //
  {
    // ALWAYS ON, then Load. The toggle is on the tile rather than in the menu because it is a STATE and
    // states belong where you can read them - that is the whole argument for deleting the second tab,
    // and it would be a hollow one if turning it on still took a right-click.
    imgui.SameLine(0, 0)
    imgui.SetCursorPosX(row_x + tile_w - load_w - arm_w - px(TILE_PAD) - px(6))
    imgui.SetCursorPosY(row_y + (tile_h - px(load_h)) * 0.5)
    if !loadable {
      imgui.BeginDisabled()
    }
    if gui_text_button("tilearm", arm_label, load_h, 10, armed, ED_ALWAYS_ON_TIP, COL_OK) {
      panel_enqueue(ps, fmt.tprintf("alwayson %s %s", armed ? "off" : "on", r.name))
    }
    if !loadable {
      imgui.EndDisabled()
    }

    imgui.SameLine(0, 0)
    imgui.SetCursorPosX(row_x + tile_w - load_w - px(TILE_PAD))
    imgui.SetCursorPosY(row_y + (tile_h - px(load_h)) * 0.5)
    if !loadable {
      imgui.BeginDisabled()
    }
    if gui_text_button(
      "tileload",
      load_label,
      load_h,
      16,
      true,
      running ? "Start this behaviour again from the top" : "Run this behaviour now, and close this window",
      COL_OK,
    ) {
      panel_enqueue(ps, fmt.tprintf("script run %s", r.name))
      ps.browser_open = false // you asked for it to run; the list has done its job
    }
    if !loadable {
      imgui.EndDisabled()
    }
  }
}

// The rename / duplicate prompt. One proc for both because they differ only in which command they emit:
// a duplicate is `script export` (build the source and write it under a new name) and a rename is
// `script rename`. Shared so the name-rule feedback can never drift between them.
@(private = "file")
gui_bhv_name_prompt :: proc(ps: ^Panel_State, from: ^string, buf: []u8, title: cstring, verb: string) {
  if from^ == "" {
    return
  }
  open := true
  if gui_begin_dialog(title, 380, 170, &open) {
    imgui.TextUnformatted(fmt.ctprintf("%s '%s' as:", verb == "rename" ? "Rename" : "Copy", from^))
    imgui.SetNextItemWidth(px(300))
    imgui.InputText("##newname", cstring(raw_data(buf)), len(buf))
    name := strings.trim_space(panel_buf_str(buf))
    ok := bhv_name_ok(name) && name != from^
    if !ok {
      imgui.PushStyleColorImVec4(.Text, name == "" ? COL_TEXT_DIM : COL_BAD)
      imgui.TextUnformatted(name == from^ ? "That is the name it already has." : BHV_NAME_RULE)
      imgui.PopStyleColor(1)
    } else if bhv_exists(name) {
      imgui.PushStyleColorImVec4(.Text, COL_BAD)
      imgui.TextUnformatted("A chart with that name already exists.")
      imgui.PopStyleColor(1)
      ok = false
    } else {
      imgui.Dummy({0, imgui.GetTextLineHeight()})
    }
    if !ok {
      imgui.BeginDisabled()
    }
    if imgui.Button(title, {px(120), 0}) {
      if verb == "rename" {
        panel_enqueue(ps, fmt.tprintf("script rename %s %s", from^, name))
      } else {
        panel_enqueue(ps, fmt.tprintf("script export %s as %s", from^, name))
      }
      ps.browser_rescan = true
      open = false
    }
    if !ok {
      imgui.EndDisabled()
    }
  }
  imgui.End()
  if !open {
    delete(from^)
    from^ = ""
  }
}

// Trim a string to <n> characters with an ellipsis, temp-allocated. Tiles have a fixed width and a
// blurb is a sentence, so something has to give.
@(private = "file")
gui_ellipsize :: proc(s: string, n: int) -> string {
  if len(s) <= n {
    return s
  }
  return fmt.tprintf("%s...", s[:max(0, n - 3)])
}
