package flyff

import "core:fmt"
import "core:strings"

import imgui "../../lib/odin-imgui"

// ===========================================================================
// THE BEHAVIOUR SETTINGS PAGE
//
// What replaced the gear popup, which held four unrelated facts (a description, a route, an area and
// one checkbox) and had nowhere to put the ten knobs that actually decide how a behaviour farms - those
// were REPL-only, because the raygui Options panel was never ported. See settings.odin for the model.
//
// A MODAL, not a plain window. It is opened from inside editor_window, which is itself inset from every
// edge, so a second ordinary window would sit under it or fight it for focus depending on what was
// clicked last. BeginPopupModal is the one shape that gets z-order, focus and the dimmed backdrop right
// without any of it being hand-rolled - and blocking the rule list underneath is correct anyway, since
// every control here changes what that list means.
//
// THE "AFFECTS" ROW IS THE POINT. Every option carries the blocks it reaches, read from the same
// `reads` declarations the runtime resolves through, so the page cannot claim an option matters to
// something it does not. Clicking one filters the page down to that block, which is the question people
// actually arrive with: not "what does density_min_gain do" but "why is this `kill` behaving like that".
// ===========================================================================

SETTINGS_PAGE_MARGIN :: f32(34)
SETTINGS_TILE_GAP :: f32(10)
SETTINGS_LABEL_W :: f32(150)
SETTINGS_FIELD_W :: f32(120)

// Page-local UI state. On Gui_Editor rather than here would mean threading it through six call sites
// that do not care; it is single-window like gui_scale, and a modal is never open twice.
@(private = "file")
settings_filter_block: string

@(private = "file")
settings_page_id :: cstring("Behaviour settings###bhvsettings")

// Called from editor_window, in the SAME window that requested it - a popup's id comes off the current
// window's id stack, so an OpenPopup in one window and a BeginPopupModal in another silently never
// appears. (The same trap gui_fields.odin's header documents.)
gui_settings_page :: proc(ps: ^Panel_State, ed: ^Gui_Editor, f: ^Gui_Frame) {
  if ed.settings_open {
    imgui.OpenPopup(settings_page_id)
    ed.settings_open = false
    settings_filter_block = "" // a fresh open is not still filtered by last time
  }
  vp := imgui.GetMainViewport()
  m := px(SETTINGS_PAGE_MARGIN)
  imgui.SetNextWindowPos({vp.Pos.x + m, vp.Pos.y + m}, .Always)
  imgui.SetNextWindowSize({vp.Size.x - 2 * m, vp.Size.y - 2 * m}, .Always)

  open := true
  if !imgui.BeginPopupModal(settings_page_id, &open, {.NoResize, .NoMove, .NoCollapse, .NoSavedSettings}) {
    return
  }
  defer imgui.EndPopup()

  settings_page_intro(ed)
  imgui.Dummy({0, px(6)})

  // Two columns of tiles. Identity and Where are about what the behaviour IS; Combat and Movement are
  // about how it farms. The split is the same one the model draws, so the page teaches it by shape.
  gap := px(SETTINGS_TILE_GAP)
  col_w := (imgui.GetContentRegionAvail().x - gap) / 2
  if imgui.BeginChild("##scol", {0, -px(78)}, {}) {
    settings_tile("stident", "IDENTITY", col_w, proc(ed: ^Gui_Editor, f: ^Gui_Frame) {
      settings_row_description(ed)
    }, ed, f)
    imgui.SameLine(0, gap)
    settings_tile("stwhere", "WHERE", col_w, proc(ed: ^Gui_Editor, f: ^Gui_Frame) {
      settings_row_route(ed)
      settings_row_fence(ed)
    }, ed, f)

    imgui.Dummy({0, gap})
    settings_tile("stcombat", "COMBAT", col_w, proc(ed: ^Gui_Editor, f: ^Gui_Frame) {
      settings_row(ed, f, .Melee_Range)
      settings_row(ed, f, .Attack_Rate_Ms)
      settings_row(ed, f, .Density)
      settings_row(ed, f, .Density_Min_Gain)
      settings_row(ed, f, .Density_Max_Detour)
    }, ed, f)
    imgui.SameLine(0, gap)
    settings_tile("stmove", "MOVEMENT", col_w, proc(ed: ^Gui_Editor, f: ^Gui_Frame) {
      settings_row(ed, f, .Reach_Gate)
      settings_row(ed, f, .Stuck_Recovery)
      settings_row(ed, f, .Preselect)
      settings_row(ed, f, .Step_Spread)
    }, ed, f)
  }
  imgui.EndChild()

  settings_global_strip(ps, f)
  if !open {
    imgui.CloseCurrentPopup()
  }
}

// The one paragraph that has to be here, because the three-tier model is not guessable from a row of
// fields: a blank means "as configured", and anything typed wins while this behaviour runs.
@(private = "file")
settings_page_intro :: proc(ed: ^Gui_Editor) {
  imgui.TextUnformatted(fmt.ctprintf("%s", ed.doc.name == "" ? "(unnamed)" : ed.doc.name))
  imgui.SameLine(0, px(10))
  tuned := behaviour_settings_tuned_count(ed.doc.settings) + (ed.doc.settings.reach_gate != .Inherit ? 1 : 0)
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  if tuned == 0 {
    imgui.TextUnformatted("farms exactly as you have things configured - it states nothing of its own")
  } else {
    imgui.TextUnformatted(fmt.ctprintf("states %d of its own; the rest follows your configuration", tuned))
  }
  imgui.PopStyleColor(1)

  if settings_filter_block != "" {
    imgui.SameLine(0, px(10))
    if gui_chip(
      "stclear",
      fmt.ctprintf("showing only what '%s' reads  x", settings_filter_block),
      COL_ACCENT,
      true,
      "Click to show every option again.",
    ) {
      settings_filter_block = ""
    }
  }
}

// A titled bordered box that hosts a run of rows. The rows are passed as a proc rather than inlined so
// the four tiles cannot drift apart in padding, title styling or width arithmetic.
@(private = "file")
settings_tile :: proc(
  id: cstring,
  title: cstring,
  width: f32,
  body: proc(ed: ^Gui_Editor, f: ^Gui_Frame),
  ed: ^Gui_Editor,
  f: ^Gui_Frame,
) {
  if imgui.BeginChild(id, {width, 0}, {.Borders, .AutoResizeY}) {
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextUnformatted(title)
    imgui.PopStyleColor(1)
    imgui.Dummy({0, px(2)})
    body(ed, f)
  }
  imgui.EndChild()
}

// ===========================================================================
// One option
// ===========================================================================

// A row is: name, the control, then the blocks it affects.
//
// THE CONTROL IS ALWAYS "INHERIT OR THIS". A numeric field is blank while it inherits and shows the
// effective number as its HINT, so the field is simultaneously "what you would get" and "empty means
// leave it alone" - two facts a spinbox pre-filled with the inherited value cannot tell apart, which is
// how a settings panel ends up silently pinning every knob it displays.
@(private = "file")
settings_row :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, id: Setting_Id) {
  def := setting_def(id)
  if def == nil || def.tier != .Behaviour {
    return
  }
  readers := setting_readers(id)
  if settings_filter_block != "" && !slice_has(readers, settings_filter_block) {
    return
  }
  imgui.PushIDInt(i32(id))
  defer imgui.PopID()

  imgui.AlignTextToFramePadding()
  imgui.TextUnformatted(fmt.ctprintf("%s", def.title))
  if imgui.IsItemHovered() {
    imgui.SetTooltip("%s", fmt.ctprintf("%s", def.help))
  }
  imgui.SameLine(px(SETTINGS_LABEL_W), 0)

  if def.kind == .Toggle {
    settings_toggle_control(ed, f, def)
  } else {
    settings_number_control(ed, f, def)
  }
  settings_affects_row(readers)
}

// Three states as three segments. A tri-state checkbox would be one control with an invisible middle
// position; three buttons say what all three ARE, and "as configured" is a phrase rather than a dash.
@(private = "file")
settings_toggle_control :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, def: ^Setting_Def) {
  current := behaviour_setting_toggle(ed.doc.settings, def.id)
  // "as configured" carries what that actually IS right now, so the neutral choice is not the one
  // option on the row whose consequence you have to go and look up.
  inherit_label := fmt.ctprintf("as configured (%s)", f.settings_yours[def.id] != 0 ? "on" : "off")
  labels := [3]cstring{inherit_label, "on", "off"}
  values := [3]Setting_Toggle{.Inherit, .On, .Off}
  for label, i in labels {
    if i > 0 {
      imgui.SameLine(0, px(4))
    }
    selected := values[i] == current
    col := selected ? (values[i] == .Off ? COL_WARN : COL_ACCENT) : COL_TEXT_DIM
    if gui_chip(fmt.ctprintf("stt%d", i), label, col, selected) && !selected {
      ed_snapshot(ed)
      behaviour_setting_set(&ed.doc.settings, def.id, values[i] == .Inherit ? "inherit" : (values[i] == .On ? "on" : "off"))
      ed.dirty = true
    }
  }
}

// A number, or blank for "as configured". The buffer is local and re-seeded from the document every
// frame the field is NOT being typed into - the caret-jump trap the editor's text_buffers exist to
// avoid does not apply, because this one field is the only consumer and IsItemActive says when to
// leave it alone.
@(private = "file")
settings_number_buffer: [32]u8
@(private = "file")
settings_number_active: Setting_Id

@(private = "file")
settings_number_control :: proc(ed: ^Gui_Editor, f: ^Gui_Frame, def: ^Setting_Def) {
  stated := behaviour_setting_text(ed.doc.settings, def.id)
  if settings_number_active != def.id {
    panel_buf_set(settings_number_buffer[:], stated)
  }
  // The hint is YOUR value, off the frame snapshot - so a blank field says both "this inherits" and
  // "here is what you would get", which a spinbox pre-filled with that number cannot distinguish from
  // an override set to the same value.
  hint := fmt.ctprintf("as configured (%s)", setting_value_text(f.settings_yours[def.id], def))
  imgui.SetNextItemWidth(px(SETTINGS_FIELD_W))
  if imgui.InputTextWithHint(
    "##stnum",
    hint,
    cstring(raw_data(settings_number_buffer[:])),
    len(settings_number_buffer),
  ) {
    settings_number_active = def.id
  }
  if imgui.IsItemActivated() {
    ed_snapshot(ed)
    settings_number_active = def.id
  }
  // COMMIT ON DEACTIVATE, not per keystroke: half-typed text is not a number, and writing "4." into an
  // f32 every frame would fight the person typing "4.5".
  if imgui.IsItemDeactivatedAfterEdit() {
    typed := strings.trim_space(panel_buf_str(settings_number_buffer[:]))
    if ok, why := behaviour_setting_set(&ed.doc.settings, def.id, typed); !ok {
      ed_msg(ed, why, true)
    } else {
      ed.dirty = true
    }
    settings_number_active = .None
  } else if !imgui.IsItemActive() && settings_number_active == def.id {
    settings_number_active = .None
  }
  if stated != "" {
    imgui.SameLine(0, px(6))
    if gui_chip("stclr", "x", COL_TEXT_DIM, false, "Back to whatever you have configured.") {
      ed_snapshot(ed)
      behaviour_setting_clear(&ed.doc.settings, def.id)
      ed.dirty = true
    }
  }
  if def.unit != "" {
    imgui.SameLine(0, px(6))
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextUnformatted(fmt.ctprintf("%s", def.unit))
    imgui.PopStyleColor(1)
  }
}

// WHICH BLOCKS THIS REACHES, derived from the block catalog rather than written here - see
// Action_Def.reads. Clicking one filters the page to it.
@(private = "file")
settings_affects_row :: proc(readers: []string) {
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted("affects")
  imgui.PopStyleColor(1)
  if len(readers) == 0 {
    imgui.SameLine(0, px(6))
    imgui.PushStyleColorImVec4(.Text, COL_WARN)
    imgui.TextUnformatted("nothing")
    imgui.PopStyleColor(1)
    return
  }
  for name, i in readers {
    imgui.SameLine(0, px(4))
    hot := settings_filter_block == name
    if gui_chip(
      fmt.ctprintf("sta%d", i),
      fmt.ctprintf("%s", name),
      hot ? COL_ACCENT : COL_TEXT_DIM,
      hot,
      "Show only the options this block reads.",
    ) {
      settings_filter_block = hot ? "" : name
    }
  }
}

// ===========================================================================
// The document's own three fields
// ===========================================================================

@(private = "file")
settings_row_description :: proc(ed: ^Gui_Editor) {
  if settings_filter_block != "" {
    return // not an option; a block filter has nothing to say about it
  }
  imgui.AlignTextToFramePadding()
  imgui.TextUnformatted("Description")
  imgui.SameLine(px(SETTINGS_LABEL_W), 0)
  if ed.desc_buffer_for != ed.doc.name {
    panel_buf_set(ed.desc_buffer[:], ed.doc.desc)
    ed.desc_buffer_for = strings.clone(ed.doc.name, context.temp_allocator)
  }
  imgui.SetNextItemWidth(-1)
  if imgui.InputTextWithHint(
    "##eddesc",
    "one line: what does this behaviour do?",
    cstring(raw_data(ed.desc_buffer[:])),
    len(ed.desc_buffer),
  ) {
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
}

// THE ROUTE. Beside the rules rather than inside them, because a route is the one genuinely ORDERED
// thing in this domain and it already has a better editor than any list could be - you draw it on the
// map. `patrol` walks whatever is named here, one stop per turn, so anything more urgent gets its go
// between stops.
@(private = "file")
settings_row_route :: proc(ed: ^Gui_Editor) {
  if settings_filter_block != "" {
    return
  }
  imgui.AlignTextToFramePadding()
  imgui.TextUnformatted("Route")
  imgui.SameLine(px(SETTINGS_LABEL_W), 0)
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
    imgui.TextWrapped("The waypoint set a 'patrol' step walks.")
  }
  imgui.PopStyleColor(1)
}

// THE FENCE. Same shape as the route above and for the same reason: the area the behaviour is allowed
// to work in is drawn on the map, not written in a list. Applied when the run starts and PUT BACK when
// it ends, so carrying one costs you nothing the next time you run something else.
@(private = "file")
settings_row_fence :: proc(ed: ^Gui_Editor) {
  if settings_filter_block != "" {
    return
  }
  imgui.AlignTextToFramePadding()
  imgui.TextUnformatted("Area")
  imgui.SameLine(px(SETTINGS_LABEL_W), 0)
  fences := fence_list_names()
  label := ed.doc.fence == "" ? cstring("(anywhere)") : fmt.ctprintf("%s", ed.doc.fence)
  imgui.SetNextItemWidth(-1)
  if imgui.BeginCombo("##edfence", label) {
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
    imgui.TextWrapped("Never target or walk outside this area while it runs. Your own fence is restored when it stops.")
  }
  imgui.PopStyleColor(1)
}

// ===========================================================================
// The global strip
// ===========================================================================

// What a behaviour CANNOT state, shown here anyway - because the question "why is it engaging at that
// range" arrives at this page whether or not the answer lives on it, and a page that simply omits
// attack_range makes it look as though nothing controls that.
@(private = "file")
settings_global_strip :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  imgui.Separator()
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted("YOUR CHARACTER - the same on every behaviour, so no behaviour may state it")
  imgui.PopStyleColor(1)

  def := setting_def(.Attack_Range)
  if def == nil {
    return
  }
  imgui.AlignTextToFramePadding()
  imgui.TextUnformatted(fmt.ctprintf("%s", def.title))
  if imgui.IsItemHovered() {
    imgui.SetTooltip("%s", fmt.ctprintf("%s", def.help))
  }
  imgui.SameLine(px(SETTINGS_LABEL_W), 0)
  // Reads the frame snapshot and enqueues a command, never touching `session` - the draw phase runs
  // with exec_mutex unlocked (see gui.odin's header). Commits on release for the same reason the Setup
  // dialog's copy of this slider does: a value written every frame creeps upward every time the page is
  // opened, and that silent drift is what once bloated attack_range to ~17.
  value := f.attack_range
  imgui.SetNextItemWidth(px(220))
  imgui.SliderFloat("##stattackrange", &value, 0, 30, "%.2f")
  if imgui.IsItemDeactivatedAfterEdit() {
    panel_enqueue(ps, fmt.tprintf("set attack_range %.3f", value))
  }
  imgui.SameLine(0, px(10))
  settings_affects_row(setting_readers(.Attack_Range))
}

@(private = "file")
slice_has :: proc(haystack: []string, needle: string) -> bool {
  for s in haystack {
    if s == needle {
      return true
    }
  }
  return false
}
