package flyff

import "core:fmt"
import "core:math"

import imgui "../../lib/odin-imgui"

// ===========================================================================
// The farm-statistics surface: a two-line widget in the bottom-left corner, and the full page
// behind it.
//
// Same contract as the rest of the UI (see the header of gui.odin) - this runs in cli_radar's
// exec_mutex-UNLOCKED draw phase, so it reads the Gui_Frame snapshot and issues every action as a
// CLI command through panel_enqueue. There are exactly two actions in here and you could type both:
// Reset is `stats reset` and the widget switch is `stats on|off`.
//
// The widget is the part that was LOST. The raygui sidebar drew a kill counter, a run timer and a
// kills/min line unconditionally while auto was on, and the imgui rebuild kept only the penya
// balance gauge - a different fact. So it sits directly under those gauges, in the same corner, and
// it is on by default.
//
// The page exists because one average is not a picture. Thirty minutes of buckets answers "is it
// still going, and when did it stop" - which is the actual question you open a bot's statistics to
// ask - and an average over the whole session can only ever smear that away.
// ===========================================================================

STATS_WIDGET_W :: f32(196) // value column width; close to GAUGE_W so the corner stack lines up
STATS_WIDGET_GAP :: f32(6) // between the widget and the gauges resting on top of it

STATS_PAGE_MARGIN :: f32(20) // inset from every viewport edge, as the chart editor uses
STATS_TILE_GAP :: f32(10)
STATS_TILE_VALUE_PX :: f32(30) // the big number, drawn with the display face (a DOWNscale, so crisp)

STATS_CHART_H :: f32(250)
STATS_CHART_PAD_LEFT :: f32(56) // y-axis label gutter
STATS_CHART_PAD_BOTTOM :: f32(22) // x-axis label gutter
STATS_CHART_PAD_TOP :: f32(8)
STATS_CHART_MIN_BAR :: f32(2) // a bucket with anything in it is never invisible

// Buckets per minute: what turns a bucket's raw count into the per-minute figure both the bars and
// the axis are drawn in. Derived, so changing STATS_BUCKET_NS cannot leave the axis lying.
STATS_PER_MINUTE :: f64(60_000_000_000) / f64(STATS_BUCKET_NS)

STATS_KILL_COL :: imgui.Vec4{0.353, 0.663, 0.902, 1.0} // COL_ACCENT - kills are the primary series
STATS_PENYA_COL :: imgui.Vec4{1.0, 0.816, 0.251, 1.0} // the gauge's gold, so penya is penya everywhere

// ===========================================================================
// The toolbar button's tooltip
// ===========================================================================

// The live numbers, on hover, so "how is it going" is answered without opening anything - the same
// job the leaderboard trophy's tooltip does for a recording span.
gui_stats_button_tip :: proc(f: ^Gui_Frame) -> cstring {
  if !f.stats_have {
    return "Farm statistics - nothing killed yet.\nClick for the page  (TAB)."
  }
  return fmt.ctprintf(
    "%d kills  -  %.1f/min  -  %s penya  -  %s/min\nfarming for %s.%s  Click for the page  (TAB).",
    f.stats_kills,
    f.stats_kills_per_minute,
    commafy(f.stats_penya),
    stats_short_penya(f.stats_penya_per_minute),
    fmt_elapsed(i64(f.stats_elapsed_seconds) * 1_000_000_000),
    f.stats_clock_running ? "" : "  The clock is STOPPED, so the rates are frozen - paused time is not farming time.",
  )
}

// ===========================================================================
// The widget (bottom-left, under the gauges)
// ===========================================================================

// Draw the corner widget and return how much vertical room it took, so gui_gauges can stack on top
// of it. 0 when it is turned off, which is also what makes the gauges sit on the floor again.
gui_stats_widget :: proc(ps: ^Panel_State, f: ^Gui_Frame) -> f32 {
  if !f.stats_on {
    return 0
  }
  viewport := imgui.GetMainViewport()
  imgui.SetNextWindowPos(
    {viewport.Pos.x + px(TOOLBAR_PAD), viewport.Pos.y + viewport.Size.y - px(TOOLBAR_PAD)},
    .Always,
    {0, 1},
  )
  imgui.PushStyleVarImVec2(.WindowPadding, {px(10), px(8)})
  // NO .NoMouseInputs, unlike the gauges above it: this one is a way in to the page, and a window
  // ImGui does not hover cannot be clicked. The cost is that clicks inside its own small rect stop
  // reaching the map - which is why the gauges, being pure readouts, keep the flag.
  visible := imgui.Begin(
    "##stats",
    nil,
    {.NoTitleBar, .NoResize, .NoMove, .NoScrollbar, .NoSavedSettings, .AlwaysAutoResize, .NoNavInputs, .NoDocking},
  )
  if visible {
    hovered := imgui.IsWindowHovered()
    // A frozen rate is dimmed rather than hidden or blanked: the number is still true (it is what the
    // last farmed minute earned), it has just stopped moving, and a reading that quietly stops moving
    // with nothing on screen to say why is the one that gets reported as a bug.
    frozen := f.stats_have && !f.stats_clock_running
    gui_stats_widget_row(
      ICON_SMART_TOY,
      fmt.ctprintf("%d", f.stats_kills),
      f.stats_have ? fmt.ctprintf("%.1f /min", f.stats_kills_per_minute) : "-",
      STATS_KILL_COL,
      frozen,
    )
    gui_stats_widget_row(
      ICON_PENYA,
      fmt.ctprintf("%s", commafy(f.stats_penya)),
      f.stats_have ? fmt.ctprintf("%s /min", stats_short_penya(f.stats_penya_per_minute)) : "-",
      STATS_PENYA_COL,
      frozen,
    )
    if hovered {
      // A hairline around the whole window, so "this one is clickable" is visible before the click
      // rather than only after it. The gauges never light up, which is the distinction.
      imgui.DrawList_AddRect(
        imgui.GetWindowDrawList(),
        imgui.GetWindowPos(),
        {imgui.GetWindowPos().x + imgui.GetWindowSize().x, imgui.GetWindowPos().y + imgui.GetWindowSize().y},
        u32_of(tint(COL_ACCENT, 0.55)),
        px(8),
      )
      imgui.SetTooltip("%s", gui_stats_button_tip(f))
      if imgui.IsMouseClicked(.Left) {
        ps.stats_open = true
      }
    }
  }
  height := imgui.GetWindowSize().y // valid between Begin and End whatever Begin returned
  imgui.End()
  imgui.PopStyleVar(1)
  return height + px(STATS_WIDGET_GAP)
}

// One row: icon in a fixed gutter, the total left-aligned, the rate right-aligned and dim. Drawn on
// the window draw list rather than with Text + SameLine for the same reason gui_gauge is - the two
// columns have to line up between the rows, and a text baseline will not do that on its own.
// `frozen` dims the RATE column only - the total keeps counting while the clock does not.
@(private = "file")
gui_stats_widget_row :: proc(icon: rune, total: cstring, rate: cstring, accent: imgui.Vec4, frozen: bool) {
  dl := imgui.GetWindowDrawList()
  line := imgui.GetTextLineHeight()

  gutter := px(GAUGE_ICON_W)
  at := imgui.GetCursorScreenPos()
  imgui.Dummy({gutter, line})
  gui_draw_icon(dl, at.x + gutter * 0.5, at.y + line * 0.5, icon, tint(accent, 0.9))
  imgui.SameLine(0, px(8))

  w := px(STATS_WIDGET_W)
  p := imgui.GetCursorScreenPos()
  imgui.Dummy({w, line})

  // A drop shadow on both columns: this sits directly on the map, and the terrain behind it is
  // whatever colour it happens to be (the same problem the transport strip's labels solve this way).
  shadow := u32_of({0, 0, 0, 0.75})
  imgui.DrawList_AddText(dl, {p.x + 1, p.y + 1}, shadow, total)
  imgui.DrawList_AddText(dl, p, u32_of({0.96, 0.98, 1, 1}), total)

  rate_w := imgui.CalcTextSize(rate).x
  rate_at := imgui.Vec2{p.x + w - rate_w, p.y}
  imgui.DrawList_AddText(dl, {rate_at.x + 1, rate_at.y + 1}, shadow, rate)
  imgui.DrawList_AddText(dl, rate_at, u32_of(tint(accent, frozen ? 0.38 : 0.95)), rate)
}

// ===========================================================================
// The page
// ===========================================================================

// Full-screen, on the chart editor's template (editor_window): a dimmed backdrop on the background
// draw list, the window inset from every edge, and the titlebar X as the only way out.
gui_stats_page :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  viewport := imgui.GetMainViewport()
  imgui.DrawList_AddRectFilled(
    imgui.GetBackgroundDrawList(),
    viewport.Pos,
    {viewport.Pos.x + viewport.Size.x, viewport.Pos.y + viewport.Size.y},
    u32_of({0.02, 0.03, 0.04, 0.72}),
  )
  m := px(STATS_PAGE_MARGIN)
  imgui.SetNextWindowPos({viewport.Pos.x + m, viewport.Pos.y + m}, .Always)
  imgui.SetNextWindowSize({viewport.Size.x - 2 * m, viewport.Size.y - 2 * m}, .Always)

  open := true
  // ###statspage, NOT ###stats: the corner widget is "##stats", which is the same ImGui id, and two
  // windows sharing an id share their stored state. They are never up in the same frame, so it would
  // have looked fine until the day one of them started remembering the other's size.
  if imgui.Begin("Farm statistics###statspage", &open, {.NoResize, .NoMove, .NoCollapse, .NoSavedSettings, .NoDocking}) {
    gui_stats_tiles(f)
    imgui.Dummy({0, px(2)})
    gui_stats_summary_line(f)
    imgui.Dummy({0, px(6)})
    gui_stats_series_tabs(ps)
    gui_stats_chart(ps, f)
    imgui.Dummy({0, px(6)})
    gui_stats_species(f)
    gui_stats_footer(ps, f)
  }
  imgui.End()
  if !open {
    ps.stats_open = false
  }
}

// --- the four headline numbers ---------------------------------------------------------------

@(private = "file")
gui_stats_tiles :: proc(f: ^Gui_Frame) {
  gap := px(STATS_TILE_GAP)
  width := (imgui.GetContentRegionAvail().x - gap * 3) / 4
  gui_stats_tile("st0", "KILLS", fmt.ctprintf("%d", f.stats_kills), STATS_KILL_COL, width)
  imgui.SameLine(0, gap)
  gui_stats_tile("st1", "KILLS / MIN", f.stats_have ? fmt.ctprintf("%.1f", f.stats_kills_per_minute) : "-", STATS_KILL_COL, width)
  imgui.SameLine(0, gap)
  gui_stats_tile("st2", "PENYA", fmt.ctprintf("%s", commafy(f.stats_penya)), STATS_PENYA_COL, width)
  imgui.SameLine(0, gap)
  gui_stats_tile("st3", "PENYA / MIN", f.stats_have ? fmt.ctprintf("%s", stats_short_penya(f.stats_penya_per_minute)) : "-", STATS_PENYA_COL, width)
}

@(private = "file")
gui_stats_tile :: proc(id: cstring, label: cstring, value: cstring, accent: imgui.Vec4, width: f32) {
  if imgui.BeginChild(id, {width, 0}, {.Borders, .AutoResizeY}) {
    imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
    imgui.TextUnformatted(label)
    imgui.PopStyleColor(1)

    // The display face DOWNscaled, not the UI face upscaled: the atlas is baked at 50px, so drawing
    // it at 30 is a reduction and stays sharp. See gui_display_font for why that second baking exists.
    font, _ := gui_display_font()
    size := px(STATS_TILE_VALUE_PX)
    at := imgui.GetCursorScreenPos()
    // The CHILD's content region, not the tile width passed in: that one is the outer width and
    // reserving it inside would overflow the child's own padding.
    imgui.Dummy({imgui.GetContentRegionAvail().x, size * 1.05})
    imgui.DrawList_AddTextImFontPtr(imgui.GetWindowDrawList(), font, size, at, u32_of(accent), value)
  }
  imgui.EndChild()
}

// The context the tiles deliberately do not carry: how long, how good it ever got, and whether it is
// still happening. One dim line, because none of it is a number you watch.
@(private = "file")
gui_stats_summary_line :: proc(f: ^Gui_Frame) {
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  defer imgui.PopStyleColor(1)
  if !f.stats_have {
    imgui.TextUnformatted("Nothing killed yet. The clock starts at the first kill, so setup time never counts as farming time.")
    return
  }
  imgui.TextUnformatted(
    fmt.ctprintf(
      "farming for %s   -   peak %.0f kills/min   -   last kill %s ago   -   penya is kill-paired only (a sale or a Perin is not income)",
      fmt_elapsed(i64(f.stats_elapsed_seconds) * 1_000_000_000),
      f.stats_peak_kills_per_minute,
      fmt_elapsed(i64(f.stats_since_last_kill_seconds) * 1_000_000_000),
    ),
  )
  if !f.stats_clock_running {
    imgui.PushStyleColorImVec4(.Text, COL_WARN)
    imgui.TextUnformatted("Clock stopped - the rates above are frozen where the farming stopped, and start moving again when it does.")
    imgui.PopStyleColor(1)
  }
}

// --- the timeline ------------------------------------------------------------------------------

// Which series the chart draws. ONE at a time and one y-axis: kills and penya share an x-axis and
// nothing else, and a dual-scale overlay of two units is a chart you have to be told how to read.
@(private = "file")
gui_stats_series_tabs :: proc(ps: ^Panel_State) {
  labels := [2]cstring{"Kills", "Penya"}
  for label, i in labels {
    if i > 0 {
      imgui.SameLine(0, px(6))
    }
    if gui_text_button(
      fmt.ctprintf("stseries%d", i),
      label,
      28,
      18,
      ps.stats_series_mode == i,
      i == 0 ? "Kills per minute, in 15-second steps" : "Penya per minute, in 15-second steps",
      i == 0 ? STATS_KILL_COL : STATS_PENYA_COL,
    ) {
      ps.stats_series_mode = i
    }
  }
  imgui.SameLine(0, px(14))
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted(fmt.ctprintf("the last %d minutes", STATS_BUCKET_COUNT * STATS_BUCKET_NS / 60_000_000_000))
  imgui.PopStyleColor(1)
}

@(private = "file")
gui_stats_chart :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  penya_mode := ps.stats_series_mode == 1
  accent := penya_mode ? STATS_PENYA_COL : STATS_KILL_COL

  dl := imgui.GetWindowDrawList()
  // Never zero: ImGui asserts on an InvisibleButton with a zero-sized axis, and a window dragged to
  // nothing would otherwise take the whole app down with it.
  w := max(imgui.GetContentRegionAvail().x, px(1))
  h := px(STATS_CHART_H)
  origin := imgui.GetCursorScreenPos()
  // An InvisibleButton IS the chart: it reserves the space AND owns the hover, which is what lets a
  // bar have a tooltip without any hit-testing of our own.
  imgui.InvisibleButton("##statschart", {w, h})
  hovered := imgui.IsItemHovered()

  x0 := origin.x + px(STATS_CHART_PAD_LEFT)
  x1 := origin.x + w
  y0 := origin.y + px(STATS_CHART_PAD_TOP)
  y1 := origin.y + h - px(STATS_CHART_PAD_BOTTOM)
  if x1 <= x0 || y1 <= y0 {
    return // a viewport too small to draw into; the numbers above still say everything
  }

  // The tallest bucket, as a per-minute figure, rounded up to something an axis can be labelled with.
  peak_kills, peak_penya := stats_series_max(f.stats_series)
  peak := penya_mode ? f64(peak_penya) * STATS_PER_MINUTE : f64(peak_kills) * STATS_PER_MINUTE
  ceiling := stats_nice_ceiling(peak)

  // --- grid + y labels. Three lines: 0, half, full. More than that on a 250px plot is texture.
  for step in 0 ..= 2 {
    fraction := f32(step) / 2
    y := y1 - (y1 - y0) * fraction
    imgui.DrawList_AddLine(dl, {x0, y}, {x1, y}, u32_of(tint(COL_BORDER, step == 0 ? 1.0 : 0.55)), 1)
    value := ceiling * f64(fraction)
    label := penya_mode ? fmt.ctprintf("%s", stats_short_penya(value)) : fmt.ctprintf("%.0f", value)
    size := imgui.CalcTextSize(label)
    imgui.DrawList_AddText(dl, {x0 - px(8) - size.x, y - size.y * 0.5}, u32_of(COL_TEXT_DIM), label)
  }

  // --- bars.
  span := (x1 - x0) / f32(STATS_BUCKET_COUNT)
  for bucket, i in f.stats_series {
    raw := penya_mode ? f64(bucket.penya) : f64(bucket.kills)
    if raw <= 0 {
      continue
    }
    value := raw * STATS_PER_MINUTE
    bar_h := max(f32(value / ceiling) * (y1 - y0), px(STATS_CHART_MIN_BAR))
    left := x0 + span * f32(i)
    right := left + max(span - px(1), px(1))
    imgui.DrawList_AddRectFilled(dl, {left, y1 - bar_h}, {right, y1}, u32_of(tint(accent, 0.9)), px(1))
  }

  // --- x labels: the window is fixed, so three marks say everything about it.
  bottom := y1 + px(5)
  minutes := STATS_BUCKET_COUNT * STATS_BUCKET_NS / 60_000_000_000
  imgui.DrawList_AddText(dl, {x0, bottom}, u32_of(COL_TEXT_DIM), fmt.ctprintf("-%dm", minutes))
  mid := fmt.ctprintf("-%dm", minutes / 2)
  imgui.DrawList_AddText(dl, {(x0 + x1) * 0.5 - imgui.CalcTextSize(mid).x * 0.5, bottom}, u32_of(COL_TEXT_DIM), mid)
  now_label: cstring = "now"
  imgui.DrawList_AddText(dl, {x1 - imgui.CalcTextSize(now_label).x, bottom}, u32_of(COL_TEXT_DIM), now_label)

  if !f.stats_have {
    empty: cstring = "nothing killed yet - the timeline fills as you farm"
    size := imgui.CalcTextSize(empty)
    imgui.DrawList_AddText(
      dl,
      {(x0 + x1) * 0.5 - size.x * 0.5, (y0 + y1) * 0.5 - size.y * 0.5},
      u32_of(tint(COL_TEXT_DIM, 0.9)),
      empty,
    )
    return
  }

  // --- hover: highlight the bucket under the cursor and say what is in it.
  if !hovered {
    return
  }
  mouse := imgui.GetMousePos()
  if mouse.x < x0 || mouse.x >= x1 {
    return
  }
  index := clamp(int((mouse.x - x0) / span), 0, STATS_BUCKET_COUNT - 1)
  left := x0 + span * f32(index)
  imgui.DrawList_AddRectFilled(dl, {left, y0}, {left + span, y1}, u32_of(tint(COL_TEXT, 0.10)))
  bucket := f.stats_series[index]
  seconds := STATS_BUCKET_NS / 1_000_000_000
  ends := i64(STATS_BUCKET_COUNT - 1 - index) * seconds
  imgui.SetTooltip(
    "%s",
    fmt.ctprintf(
      "%s to %s ago\n%d kills  (%.0f/min)\n%s penya",
      fmt_elapsed((ends + seconds) * 1_000_000_000),
      ends == 0 ? "now" : fmt.ctprintf("%s", fmt_elapsed(ends * 1_000_000_000)),
      bucket.kills,
      f64(bucket.kills) * STATS_PER_MINUTE,
      commafy(bucket.penya),
    ),
  )
}

// Round a value up to 1, 2 or 5 times a power of ten, so the axis is labelled in numbers a person
// would have chosen. Never returns 0 - an axis with a zero ceiling divides by it.
@(private = "file")
stats_nice_ceiling :: proc(value: f64) -> f64 {
  if value <= 0 {
    return 1
  }
  magnitude := math.pow(f64(10), math.floor(math.log10(value)))
  for step in ([]f64{1, 2, 5}) {
    if value <= step * magnitude {
      return step * magnitude
    }
  }
  return 10 * magnitude
}

// --- what has been dying ------------------------------------------------------------------------

@(private = "file")
gui_stats_species :: proc(f: ^Gui_Frame) {
  if len(f.stats_species) == 0 {
    return
  }
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted(fmt.ctprintf("BY SPECIES  (%d)", len(f.stats_species)))
  imgui.PopStyleColor(1)

  // Whatever room is left above the footer, so a long list scrolls rather than pushing Reset off the
  // bottom of the page.
  footer := imgui.GetTextLineHeightWithSpacing() + px(38)
  height := max(imgui.GetContentRegionAvail().y - footer, px(60))
  if imgui.BeginChild("##statsspecies", {0, height}, {.Borders}) {
    top := f.stats_species[0].kills // the rows are sorted descending, so this is the widest bar
    dl := imgui.GetWindowDrawList()
    for row in f.stats_species {
      line := imgui.GetTextLineHeight()
      w := imgui.GetContentRegionAvail().x
      at := imgui.GetCursorScreenPos()
      imgui.Dummy({w, line})
      // The share bar sits BEHIND the text rather than beside it: the name is the thing you read and
      // a column of bars would push it into a third of the width for no extra information.
      fraction := top > 0 ? f32(row.kills) / f32(top) : 0
      imgui.DrawList_AddRectFilled(dl, at, {at.x + w * fraction, at.y + line}, u32_of(tint(STATS_KILL_COL, 0.16)), px(3))
      imgui.DrawList_AddText(dl, {at.x + px(6), at.y}, u32_of(COL_TEXT), fmt.ctprintf("%s", row.name))
      count := fmt.ctprintf("%d", row.kills)
      imgui.DrawList_AddText(dl, {at.x + w - px(6) - imgui.CalcTextSize(count).x, at.y}, u32_of(COL_TEXT_DIM), count)
    }
  }
  imgui.EndChild()
}

@(private = "file")
gui_stats_footer :: proc(ps: ^Panel_State, f: ^Gui_Frame) {
  if gui_text_button("streset", "Reset", 26, 18, false, "Zero the counters, the species tally and the timeline  ('stats reset')", COL_BAD) {
    panel_enqueue(ps, "stats reset")
  }
  imgui.SameLine(0, px(8))
  widget_label: cstring = f.stats_on ? "Widget: on" : "Widget: off"
  if gui_text_button("stwidget", widget_label, 26, 18, f.stats_on, "The two-line readout in the bottom-left corner  ('stats on|off')") {
    panel_enqueue(ps, f.stats_on ? "stats off" : "stats on")
  }
  imgui.SameLine(0, px(14))
  imgui.PushStyleColorImVec4(.Text, COL_TEXT_DIM)
  imgui.TextUnformatted("Counts hand kills too. The clock only runs while farming, so a pause never dilutes a rate. Reset on attach.")
  imgui.PopStyleColor(1)
}
